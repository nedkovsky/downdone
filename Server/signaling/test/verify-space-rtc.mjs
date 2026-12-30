import { spawn, execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, writeFileSync, unlinkSync, statSync, rmSync, utimesSync } from 'node:fs';
import { createHash, randomBytes } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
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
    const allDrags = [];
    const rl = createInterface({ input: proc.stdout });
    rl.on('line', line => {
      let parsed;
      try { parsed = JSON.parse(line); } catch { console.log(`[${label}] ${line}`); return; }
      if (parsed.event === 'DRAG') allDrags.push(parsed);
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
      allDrags,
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
              // Report event names only. Never include credentials or signed frames.
              const recent = queue.slice(-8).map(m => m.event).join(',');
              reject(new Error(`${label} timed out waiting for event (${pred.toString().slice(0, 120)}), queued: ${recent}`));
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

    // Phase 5: zone & nested-card drags with 3 upgraded guests + 1 legacy subscriber.
    clearTimeout(phaseTimer);
    const phase5Timer = setTimeout(() => { killAll(); }, 60000);
    try {
      const zDragHost = makeJsonClient(spawnTracked(process.argv[2], [String(tPort)]), 'zone-drag-host');
      zDragHost.send('seed-zone-drag');
      const zRoom = await zDragHost.next(m => m.url && m.pin);
      const startZoneWriter = async (name, legacyDrag = false) => {
        const client = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), name);
        client.send(JSON.stringify({ url: zRoom.url, pin: zRoom.pin, name, legacyDrag }));
        const ready = await client.next(m => m.event === 'READY');
        assert.equal(ready.supportsZoneCommands, true);
        assert.equal(ready.supportsZoneDrag, true);
        return { client, ready };
      };
      const [pA, pB, pObs, pLeg] = await Promise.all([
        startZoneWriter('ZDragA', false),
        startZoneWriter('ZDragB', false),
        startZoneWriter('ZObserver', false),
        startZoneWriter('ZLegacy', true),
      ]);
      const zA = pA.client, zB = pB.client, zObs = pObs.client, zLeg = pLeg.client;
      const upgraded = [zA, zB, zObs];
      const allFour = [zA, zB, zObs, zLeg];
      await Promise.all(allFour.map(cursorReady));

      const child1Id = zRoom.child1Id;
      const child2Id = zRoom.child2Id;
      const looseId = zRoom.looseId;
      let expectedRev = BigInt(zRoom.revision);
      let expectedOpLog = BigInt(zRoom.opLogCount);

      const inspectHost = async () => {
        zDragHost.send('inspect-zone-drag');
        const snap = await zDragHost.next(m => m.bulkJson !== undefined);
        return {
          revision: BigInt(snap.revision),
          opLogCount: BigInt(snap.opLogCount),
          zones: JSON.parse(snap.zonesJson),
          items: JSON.parse(snap.itemsJson),
          bulk: JSON.parse(snap.bulkJson),
        };
      };
      const checkHostCounts = async (label) => {
        const s = await inspectHost();
        assert.equal(s.revision, expectedRev, `${label}: revision mismatch`);
        assert.equal(s.opLogCount, expectedOpLog, `${label}: opLogCount mismatch`);
        return s;
      };
      const waitDrag = (client, kind, id, status, zoneId = undefined) => client.next(m =>
        m.event === 'DRAG' && m.targetKind === kind && m.targetId === id && m.status === status &&
        (zoneId === undefined || m.zoneId === zoneId), 6000);
      const broadcastDrag = async (kind, id, status, ownerDeviceId, expectedToken = undefined, zoneId = undefined) => {
        const evs = await Promise.all(upgraded.map(c => waitDrag(c, kind, id, status, zoneId)));
        const tok = expectedToken ?? evs[0].token;
        assert.match(tok, /^[1-9][0-9]*$/);
        for (const ev of evs) {
          assert.equal(ev.peerId, ownerDeviceId);
          assert.equal(ev.token, tok);
        }
        return tok;
      };
      const waitResult = async (client, expectedStatus) => {
        const res = await client.next(m => m.event === 'RESULT');
        assert.equal(res.status, expectedStatus);
        return res;
      };
      const drainLegacyCheck = async () => {
        zLeg.send('state');
        await zLeg.next(m => m.event === 'STATE');
      };
      const sleep = ms => new Promise(r => setTimeout(r, ms));
      const worldToScreen = (p, scale, panX, panY) => ({ x: p.x * scale + panX, y: p.y * scale + panY });
      const screenToWorld = (s, scale, panX, panY) => ({ x: (s.x - panX) / scale, y: (s.y - panY) / scale });

      // 5.1 Order 1: Zone drag blocks child grab and untokenized bypass commands (including owner dissolve).
      zB.send('create-zone member-zone MemberZone 1500 100');
      assert.equal((await waitResult(zB, 'applied')).synced, true);
      expectedRev += 1n; expectedOpLog += 1n;
      await Promise.all(allFour.map(async c => { c.send(`wait-rev ${expectedRev}`); await c.next(m => m.event === 'SYNCED'); }));

      zA.send('drag-begin-zone member-zone');
      const mTok = await broadcastDrag('zone', 'member-zone', 'granted', pA.ready.deviceId);
      zB.send('dissolve-zone member-zone');
      await waitResult(zB, 'denied');
      zA.send(`drag-cancel ${mTok}`);
      await broadcastDrag('zone', 'member-zone', 'released', pA.ready.deviceId, mTok);
      await checkHostCounts('after member-zone owner dissolve block');

      zA.send('drag-begin-zone shared-zone');
      const zTok1 = await broadcastDrag('zone', 'shared-zone', 'granted', pA.ready.deviceId);
      zB.send(`drag-begin-item ${child1Id}`);
      assert.equal((await waitDrag(zB, 'card', child1Id, 'denied', 'shared-zone')).token, '0');
      for (const cmd of [
        `move-zone 200 200`,
        `move-child ${child1Id} 200 200`,
        `put-item ${looseId} shared-zone`,
        `extract-item ${child1Id} shared-zone`,
        `transfer-item ${child1Id} shared-zone other-zone`,
      ]) {
        zB.send(cmd);
        await waitResult(zB, 'denied');
      }
      zA.send(`drag-cancel ${zTok1}`);
      await broadcastDrag('zone', 'shared-zone', 'released', pA.ready.deviceId, zTok1);
      await checkHostCounts('Phase 5.1 zone blocks child');
      console.log('PASS Phase 5.1: zone drag blocks child grab, untokenized moves/put/extract/transfer, and owner dissolve');

      // 5.2 Order 2: Child drag blocks zone grab and untokenized bypass commands.
      zA.send(`drag-begin-item ${child1Id}`);
      const cTok1 = await broadcastDrag('card', child1Id, 'granted', pA.ready.deviceId, undefined, 'shared-zone');
      zB.send('drag-begin-zone shared-zone');
      assert.equal((await waitDrag(zB, 'zone', 'shared-zone', 'denied')).token, '0');
      for (const cmd of [
        `move-zone 250 250`,
        `extract-item ${child1Id} shared-zone`,
        `put-item ${looseId} shared-zone`,
        `move-child ${child1Id} 250 250`,
      ]) {
        zB.send(cmd);
        await waitResult(zB, 'denied');
      }
      zA.send(`drag-cancel ${cTok1}`);
      await broadcastDrag('card', child1Id, 'released', pA.ready.deviceId, cTok1, 'shared-zone');
      await checkHostCounts('Phase 5.2 child blocks zone');
      console.log('PASS Phase 5.2: nested child drag blocks zone grab and untokenized bypass commands');

      // 5.3 Same-ID namespace separation: free card "same-id" and zone "same-id" drag simultaneously.
      zA.send('drag-begin-item same-id');
      const freeSameTok = await broadcastDrag('card', 'same-id', 'granted', pA.ready.deviceId);
      const legSameGrant = await waitDrag(zLeg, 'card', 'same-id', 'granted');
      assert.equal(legSameGrant.token, freeSameTok);
      zB.send('drag-begin-zone same-id');
      const zoneSameTok = await broadcastDrag('zone', 'same-id', 'granted', pB.ready.deviceId);
      assert.notEqual(zoneSameTok, freeSameTok);
      zA.send(`drag-cancel ${freeSameTok}`);
      await broadcastDrag('card', 'same-id', 'released', pA.ready.deviceId, freeSameTok);
      assert.equal((await waitDrag(zLeg, 'card', 'same-id', 'released')).token, freeSameTok);
      zB.send(`drag-cancel ${zoneSameTok}`);
      await broadcastDrag('zone', 'same-id', 'released', pB.ready.deviceId, zoneSameTok);
      await checkHostCounts('Phase 5.3 same-id namespace');
      console.log('PASS Phase 5.3: same-id free card and zone drag independently; legacy sees only free card');

      // 5.4 Two different children of the same zone drag independently.
      const baseHost = await checkHostCounts('Phase 5.4 base');
      const baseSharedZone = baseHost.zones.find(z => z.zone_id === 'shared-zone');
      const baseChild1 = baseHost.items.find(i => i.item_id === child1Id);
      const baseChild2 = baseHost.items.find(i => i.item_id === child2Id);

      zA.send(`drag-begin-item ${child1Id}`);
      zB.send(`drag-begin-item ${child2Id}`);
      const sibTokA = await broadcastDrag('card', child1Id, 'granted', pA.ready.deviceId, undefined, 'shared-zone');
      const sibTokB = await broadcastDrag('card', child2Id, 'granted', pB.ready.deviceId, undefined, 'shared-zone');
      assert.notEqual(sibTokA, sibTokB);
      zA.send(`drag-preview ${sibTokA} 145.5 160.25`);
      zB.send(`drag-preview ${sibTokB} 355.75 180.5`);
      await Promise.all([
        waitDrag(zObs, 'card', child1Id, 'preview', 'shared-zone'),
        waitDrag(zObs, 'card', child2Id, 'preview', 'shared-zone'),
      ]);
      zObs.send(`display-item ${child1Id}`);
      const d1 = await zObs.next(m => m.event === 'DISPLAY-ITEM' && m.itemId === child1Id);
      zObs.send(`display-item ${child2Id}`);
      const d2 = await zObs.next(m => m.event === 'DISPLAY-ITEM' && m.itemId === child2Id);
      assert.deepEqual([d1.x, d1.y], [145.5, 160.25]);
      assert.deepEqual([d2.x, d2.y], [355.75, 180.5]);
      await checkHostCounts('Phase 5.4 previews do not write');

      // Child 1 commits (bumps parent zone.revision); Child 2 finishing with stale zone rev conflicts & rolls back.
      zA.send(`drag-finish-item ${sibTokA} ${child1Id} 145.5 160.25`);
      await broadcastDrag('card', child1Id, 'released', pA.ready.deviceId, sibTokA, 'shared-zone');
      assert.equal((await waitResult(zA, 'applied')).synced, true);
      expectedRev += 1n; expectedOpLog += 1n;

      zB.send(`drag-finish-item ${sibTokB} ${child2Id} 355.75 180.5 - shared-zone ${baseSharedZone.revision}`);
      await broadcastDrag('card', child2Id, 'released', pB.ready.deviceId, sibTokB, 'shared-zone');
      await waitResult(zB, 'conflict');
      zObs.send(`display-item ${child2Id}`);
      const d2Back = await zObs.next(m => m.event === 'DISPLAY-ITEM' && m.itemId === child2Id);
      assert.deepEqual([d2Back.x, d2Back.y], [baseChild2.x, baseChild2.y]);

      // Sync, re-grab Child 2, and finish cleanly.
      zB.send(`wait-rev ${expectedRev}`);
      await zB.next(m => m.event === 'SYNCED');
      zB.send(`drag-begin-item ${child2Id}`);
      const sibTokB2 = await broadcastDrag('card', child2Id, 'granted', pB.ready.deviceId, undefined, 'shared-zone');
      zB.send(`drag-finish-item ${sibTokB2} ${child2Id} 355.75 180.5`);
      await broadcastDrag('card', child2Id, 'released', pB.ready.deviceId, sibTokB2, 'shared-zone');
      assert.equal((await waitResult(zB, 'applied')).synced, true);
      expectedRev += 1n; expectedOpLog += 1n;
      await Promise.all(upgraded.map(async c => { c.send(`wait-rev ${expectedRev}`); await c.next(m => m.event === 'SYNCED'); }));
      const afterSib = await checkHostCounts('Phase 5.4 after both siblings');
      const s1 = afterSib.items.find(i => i.item_id === child1Id);
      const s2 = afterSib.items.find(i => i.item_id === child2Id);
      assert.deepEqual([s1.x, s1.y], [145.5, 160.25]);
      assert.deepEqual([s2.x, s2.y], [355.75, 180.5]);
      assert.equal(BigInt(s1.revision), BigInt(baseChild1.revision) + 1n);
      assert.equal(BigInt(s2.revision), BigInt(baseChild2.revision) + 1n);
      console.log('PASS Phase 5.4: two siblings drag independently, stale parent rev conflicts & rolls back, converged');

      // 5.5 Different local scales, preview loss, outgoing & incoming reorder, TTL expiry,
      // late/foreign/substituted/replayed tokens, successful finish, and disconnect release.
      zA.send('drag-begin-zone shared-zone');
      const oldZoneTok = await broadcastDrag('zone', 'shared-zone', 'granted', pA.ready.deviceId);
      const scaleA = 0.5, scaleB = 1.75, scaleObs = 2.5;
      const worldP1 = screenToWorld(worldToScreen({ x: 220.25, y: 140.5 }, scaleA, -30, 40), scaleA, -30, 40);
      zA.send(`drag-preview ${oldZoneTok} ${worldP1.x} ${worldP1.y}`);
      assert.equal((await zA.next(m => m.event === 'PREVIEW-SENT')).ok, true);
      const obsP1 = await waitDrag(zObs, 'zone', 'shared-zone', 'preview');
      assert.deepEqual([obsP1.x, obsP1.y], [220.25, 140.5]);
      const obsScreen = worldToScreen({ x: obsP1.x, y: obsP1.y }, scaleObs, 15, -25);
      const bScreen = worldToScreen({ x: obsP1.x, y: obsP1.y }, scaleB, 0, 10);
      assert.deepEqual(screenToWorld(obsScreen, scaleObs, 15, -25), { x: 220.25, y: 140.5 });
      assert.deepEqual(screenToWorld(bScreen, scaleB, 0, 10), { x: 220.25, y: 140.5 });

      const zoneBefore = afterSib.zones.find(z => z.zone_id === 'shared-zone');
      zObs.send(`display-item ${child1Id}`);
      const c1Derived = await zObs.next(m => m.event === 'DISPLAY-ITEM' && m.itemId === child1Id);
      assert.equal(c1Derived.x, worldP1.x + (s1.x - zoneBefore.x));
      assert.equal(c1Derived.y, worldP1.y + (s1.y - zoneBefore.y));

      // Drop preview + reorder previews (outgoing seq 3 after seq 4, incoming reorder on observer).
      await sleep(60);
      zA.send(`drag-drop-preview ${oldZoneTok} 250 150`);
      await zA.next(m => m.event === 'PREVIEW-DROPPED');
      await sleep(60);
      zA.send('drag-reorder-preview');
      await zA.next(m => m.event === 'REORDER-ARMED');
      zObs.send('drag-reorder-incoming-preview');
      await zObs.next(m => m.event === 'INCOMING-REORDER-ARMED');
      zA.send(`drag-preview ${oldZoneTok} 260 160`);
      await zA.next(m => m.event === 'PREVIEW-SENT');
      await sleep(60);
      zA.send(`drag-preview ${oldZoneTok} 270 170`);
      await zA.next(m => m.event === 'PREVIEW-REORDERED');
      await sleep(60);
      zA.send(`drag-preview ${oldZoneTok} 280 180`);
      await zObs.next(m => m.event === 'INCOMING-PREVIEW-REORDERED');
      zObs.send('display-zone shared-zone');
      const obsAfterReorder = await zObs.next(m => m.event === 'DISPLAY-ZONE' && m.zoneId === 'shared-zone');
      assert.deepEqual([obsAfterReorder.x, obsAfterReorder.y], [280, 180]);
      await checkHostCounts('Phase 5.5 previews leave opLog untouched');

      // Wait for 2000ms TTL expiry -> automatic release & return to confirmed position.
      await broadcastDrag('zone', 'shared-zone', 'released', pA.ready.deviceId, oldZoneTok);
      zObs.send('display-zone shared-zone');
      const obsExpired = await zObs.next(m => m.event === 'DISPLAY-ZONE' && m.zoneId === 'shared-zone');
      assert.deepEqual([obsExpired.x, obsExpired.y], [zoneBefore.x, zoneBefore.y]);
      zObs.send(`display-item ${child1Id}`);
      const c1Expired = await zObs.next(m => m.event === 'DISPLAY-ITEM' && m.itemId === child1Id);
      assert.deepEqual([c1Expired.x, c1Expired.y], [s1.x, s1.y]);

      // New grab by B; A sends late finish (oldTok) and foreign finish (newTok) -> both denied.
      zB.send('drag-begin-zone shared-zone');
      const newZoneTok = await broadcastDrag('zone', 'shared-zone', 'granted', pB.ready.deviceId);
      assert.notEqual(newZoneTok, oldZoneTok);
      zA.send(`drag-finish-zone ${oldZoneTok} shared-zone 999 999`);
      await waitResult(zA, 'denied');
      zA.send(`drag-finish-zone ${newZoneTok} shared-zone 999 999`);
      await waitResult(zA, 'denied');

      // Target substitution by B (other-zone with shared-zone token) -> released & denied.
      zB.send(`drag-finish-zone ${newZoneTok} other-zone 700 200`);
      await broadcastDrag('zone', 'shared-zone', 'released', pB.ready.deviceId, newZoneTok);
      await waitResult(zB, 'denied');
      await checkHostCounts('Phase 5.5 token abuse zero writes');

      // Successful finish by B + replay denial.
      zB.send('drag-begin-zone shared-zone');
      const okZoneTok = await broadcastDrag('zone', 'shared-zone', 'granted', pB.ready.deviceId);
      zB.send(`drag-drop-preview ${okZoneTok} 300 210`);
      await zB.next(m => m.event === 'PREVIEW-DROPPED');
      zB.send(`drag-finish-zone ${okZoneTok} shared-zone 305.5 215.25`);
      await broadcastDrag('zone', 'shared-zone', 'released', pB.ready.deviceId, okZoneTok);
      const okZoneRes = await waitResult(zB, 'applied');
      assert.equal(okZoneRes.synced, true);
      expectedRev += 1n; expectedOpLog += 1n;
      zB.send('retry-last');
      await waitResult(zB, 'denied');
      await Promise.all(upgraded.map(async c => { c.send(`wait-rev ${expectedRev}`); await c.next(m => m.event === 'SYNCED'); }));
      const afterMoveZ = await checkHostCounts('Phase 5.5 after move_zone');
      const zMoved = afterMoveZ.zones.find(z => z.zone_id === 'shared-zone');
      const c1Moved = afterMoveZ.items.find(i => i.item_id === child1Id);
      assert.deepEqual([zMoved.x, zMoved.y], [305.5, 215.25]);
      assert.equal(c1Moved.x, 305.5 + (s1.x - zoneBefore.x));
      assert.equal(c1Moved.y, 215.25 + (s1.y - zoneBefore.y));
      assert.equal(c1Moved.revision, s1.revision);
      console.log('PASS Phase 5.5: scales, loss/reorder, TTL rollback, late/foreign/substituted/replayed token denial, move_zone converged');

      // 5.6 Bulk zone with 100 children: 1 preview frame derives all 100 positions; 1 op & 1 delta per guest, 0 pages.
      const bulkBefore = await checkHostCounts('Phase 5.6 before');
      const bulkZone0 = bulkBefore.zones.find(z => z.zone_id === 'bulk-zone');
      zB.send('stats');
      const preStatsB = await zB.next(m => m.event === 'STATS');
      zObs.send('stats');
      const preStatsObs = await zObs.next(m => m.event === 'STATS');

      zB.send('drag-begin-zone bulk-zone');
      const bulkTok = await broadcastDrag('zone', 'bulk-zone', 'granted', pB.ready.deviceId);
      zB.send(`drag-preview ${bulkTok} -40.25 755.5`);
      await waitDrag(zObs, 'zone', 'bulk-zone', 'preview');
      zObs.send('display-bulk bulk-zone');
      const bulkDisp = await zObs.next(m => m.event === 'DISPLAY-BULK' && m.zoneId === 'bulk-zone');
      assert.equal(bulkDisp.items.length, 100);
      for (const orig of bulkBefore.bulk) {
        const d = bulkDisp.items.find(it => it.item_id === orig.item_id);
        assert.ok(d);
        assert.equal(d.x, -40.25 + (orig.x - bulkZone0.x));
        assert.equal(d.y, 755.5 + (orig.y - bulkZone0.y));
      }

      zB.send(`drag-finish-zone ${bulkTok} bulk-zone -40.25 755.5`);
      await broadcastDrag('zone', 'bulk-zone', 'released', pB.ready.deviceId, bulkTok);
      assert.equal((await waitResult(zB, 'applied')).synced, true);
      expectedRev += 1n; expectedOpLog += 1n;
      zObs.send(`wait-rev ${expectedRev}`);
      await zObs.next(m => m.event === 'SYNCED');
      await sleep(130);
      zB.send('stats');
      const postStatsB = await zB.next(m => m.event === 'STATS');
      zObs.send('stats');
      const postStatsObs = await zObs.next(m => m.event === 'STATS');
      assert.equal(postStatsB.zoneDeltas - preStatsB.zoneDeltas, 1, 'bulk-zone: B must receive 1 zone_delta');
      assert.equal(postStatsObs.zoneDeltas - preStatsObs.zoneDeltas, 1, 'bulk-zone: Observer must receive 1 zone_delta');
      assert.equal(postStatsB.syncRequests - preStatsB.syncRequests, 0, 'bulk-zone: B must send 0 sync requests');
      assert.equal(postStatsObs.syncRequests - preStatsObs.syncRequests, 0, 'bulk-zone: Observer must send 0 sync requests');
      assert.equal(postStatsB.snapshotPages - preStatsB.snapshotPages, 0, 'bulk-zone: B must receive 0 snapshot pages');
      assert.equal(postStatsObs.snapshotPages - preStatsObs.snapshotPages, 0, 'bulk-zone: Observer must receive 0 snapshot pages');
      const bulkAfter = await checkHostCounts('Phase 5.6 after');
      for (const orig of bulkBefore.bulk) {
        const moved = bulkAfter.bulk.find(it => it.item_id === orig.item_id);
        assert.equal(moved.x, -40.25 + (orig.x - bulkZone0.x));
        assert.equal(moved.y, 755.5 + (orig.y - bulkZone0.y));
        assert.equal(moved.revision, orig.revision);
      }
      console.log('PASS Phase 5.6: 100-child bulk-zone preview derived with zero drift; 1 op, 1 zone_delta, 0 snapshot pages per guest');

      // 5.7 Disconnect releases active nested-card drag cleanly.
      zA.send(`drag-begin-item ${child1Id}`);
      const discTok = await broadcastDrag('card', child1Id, 'granted', pA.ready.deviceId, undefined, 'shared-zone');
      await zA.stop();
      await Promise.all([zB, zObs].map(async c => {
        assert.equal((await waitDrag(c, 'card', child1Id, 'released', 'shared-zone')).token, discTok);
      }));
      // Wait for temporary member departure accessGeneration bump.
      const discDeadline = Date.now() + 5000;
      for (;;) {
        const s = await inspectHost();
        assert.equal(s.opLogCount, expectedOpLog);
        if (s.revision === expectedRev + 1n) { expectedRev += 1n; break; }
        assert.ok(Date.now() < discDeadline, 'missing temporary member departure in Phase 5');
        await sleep(25);
      }
      console.log('PASS Phase 5.7: disconnect released active nested-card drag cleanly');

      // 5.8 Legacy subscriber compatibility: sync all remaining peers after accessGeneration bump,
      // then verify legacy subscriber still receives free-card drag events and preview.
      await drainLegacyCheck();
      await Promise.all([zB, zObs, zLeg].map(async c => {
        c.send(`wait-rev ${expectedRev}`);
        await c.next(m => m.event === 'SYNCED');
      }));
      await Promise.all([zB, zObs, zLeg].map(cursorReady));
      await sleep(50);
      zB.send('drag-begin');
      const freeLegacyGrant = await Promise.all([zB, zObs, zLeg].map(c => waitDrag(c, 'card', looseId, 'granted')));
      const freeTok = freeLegacyGrant[0].token;
      assert.equal(freeLegacyGrant[2].token, freeTok);
      zB.send(`drag-preview ${freeTok} 555.25 444.5`);
      const legPreview = await waitDrag(zLeg, 'card', looseId, 'preview');
      assert.deepEqual([legPreview.x, legPreview.y], [555.25, 444.5]);
      zB.send(`drag-finish ${freeTok} 560.5 450.25`);
      const mvSent = await zB.next(m => m.event === 'MOVE-SENT');
      assert.equal((await zB.next(m => m.event === 'MOVE-RESULT' && m.id === mvSent.id)).status, 'applied');
      await Promise.all([zB, zObs, zLeg].map(async c => {
        assert.equal((await waitDrag(c, 'card', looseId, 'released')).token, freeTok);
      }));
      expectedRev += 1n; expectedOpLog += 1n;
      zLeg.send(`wait-rev ${expectedRev}`);
      const legSynced = await zLeg.next(m => m.event === 'SYNCED');
      assert.deepEqual([legSynced.looseX, legSynced.looseY], [560.5, 450.25]);
      const badLegacyDrags = zLeg.allDrags.filter(e => e.targetKind !== 'card' || e.zoneId !== undefined);
      assert.deepEqual(badLegacyDrags, [], 'legacy subscriber must receive zero extended zone/nested-card drag events');
      await checkHostCounts('Phase 5.8 after free-card drag');
      console.log('PASS Phase 5.7–5.8: disconnect release and legacy subscriber compatibility verified');

      await Promise.all([zB.stop(), zObs.stop(), zLeg.stop()]);
      await zDragHost.stop();
    } finally {
      clearTimeout(phase5Timer);
    }

    // Phase 6: Real Swift organizer drag with 0 guests -> first guest joins ->
    // bidirectional contention & previews (loose card, nested child, zone),
    // moveItemOnBoard bypass denied, TTL expiry + late finish denied,
    // pause/save/restart token floor, cancel/close release, 100-child bulk-zone delta.
    const phase6Timer = setTimeout(() => { killAll(); }, 60000);
    try {
      const oHost = makeJsonClient(spawnTracked(process.argv[2], [String(tPort)]), 'org-drag-host');
      oHost.send('seed-zone-drag');
      const oRoom = await oHost.next(m => m.url && m.pin);
      let oExpectedRev = BigInt(oRoom.revision);
      let oExpectedOpLog = BigInt(oRoom.opLogCount);
      const oHostId = oRoom.hostDeviceId;
      const oChild1Id = oRoom.child1Id;
      const oLooseId = oRoom.looseId;

      const oInspect = async () => {
        oHost.send('inspect-zone-drag');
        const snap = await oHost.next(m => m.bulkJson !== undefined);
        return {
          revision: BigInt(snap.revision),
          opLogCount: BigInt(snap.opLogCount),
          zones: JSON.parse(snap.zonesJson),
          items: JSON.parse(snap.itemsJson),
          bulk: JSON.parse(snap.bulkJson),
        };
      };
      const oCheckCounts = async label => {
        const s = await oInspect();
        assert.equal(s.revision, oExpectedRev, `${label}: revision mismatch`);
        assert.equal(s.opLogCount, oExpectedOpLog, `${label}: opLogCount mismatch`);
        return s;
      };
      const oWaitHostEvent = async predicate => {
        const deadline = Date.now() + 5000;
        for (;;) {
          oHost.send('org-drag-events');
          const res = await oHost.next(m => m.event === 'ORG-DRAG-EVENTS');
          const events = JSON.parse(res.eventsJson);
          const found = events.find(predicate);
          if (found) return found;
          assert.ok(Date.now() < deadline, 'timed out waiting for host drag event');
          await new Promise(r => setTimeout(r, 25));
        }
      };
      const oWaitDrag = (client, kind, id, status, zoneId = undefined) => client.next(m =>
        m.event === 'DRAG' && m.targetKind === kind && m.targetId === id && m.status === status &&
        (zoneId === undefined || m.zoneId === zoneId), 6000);
      const oSleep = ms => new Promise(r => setTimeout(r, ms));

      // 6.1 Organizer grabs & previews zone with 0 guests; first guest syncs without dropping lease.
      oHost.send('org-drag-begin-zone shared-zone');
      const oBegin0 = await oHost.next(m => m.event === 'ORG-DRAG-BEGIN');
      assert.equal(oBegin0.ok, 'true');
      const oTok0 = oBegin0.token;
      oHost.send(`org-drag-preview ${oTok0} 180.5 140.25`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      oHost.send(`org-display-item ${oChild1Id}`);
      const oDisp0 = await oHost.next(m => m.event === 'ORG-DISPLAY-ITEM');
      assert.equal(Number(oDisp0.x), 180.5 + 20.5);
      assert.equal(Number(oDisp0.y), 140.25 + 30.25);

      const startOrgGuest = async name => {
        const client = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), name);
        client.send(JSON.stringify({ url: oRoom.url, pin: oRoom.pin, name, legacyDrag: false }));
        const ready = await client.next(m => m.event === 'READY');
        assert.equal(ready.supportsZoneDrag, true);
        return { client, ready };
      };
      const [ogA, ogObs] = await Promise.all([
        startOrgGuest('OrgGuestA'),
        startOrgGuest('OrgObserver'),
      ]);
      const gA = ogA.client, gObs = ogObs.client;
      await Promise.all([gA, gObs].map(cursorReady));
      await oSleep(50);

      // Lease survived first guest initial v2 sync.
      oHost.send('org-active-drags');
      const active0 = JSON.parse((await oHost.next(m => m.event === 'ORG-ACTIVE-DRAGS')).dragsJson);
      assert.equal(active0.length, 1);
      assert.equal(active0[0].token, oTok0);
      assert.equal(active0[0].peerId, oHostId);

      // Guest cannot grab child while organizer holds parent zone.
      gA.send(`drag-begin-item ${oChild1Id}`);
      assert.equal((await oWaitDrag(gA, 'card', oChild1Id, 'denied', 'shared-zone')).token, '0');
      // moveItemOnBoard bypass denied during active host session.
      oHost.send(`org-move-bypass ${oLooseId} 999 999`);
      assert.equal((await oHost.next(m => m.event === 'ORG-MOVE-BYPASS')).blocked, 'true');

      // Preview after guest subscribed reaches both guests.
      await oSleep(60);
      oHost.send(`org-drag-preview ${oTok0} 210.25 160.5`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      oHost.send(`org-drag-cancel ${oTok0}`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-CANCEL')).ok, 'true');
      await oCheckCounts('Phase 6.1 after 0-guest drag + cancel');
      console.log('PASS Phase 6.1: 0-guest organizer drag survives first guest sync, blocks guest child grab & bypass');

      // 6.2 Contention order 1: Guest holds zone -> Organizer denied -> Guest previews visible on Host -> Guest cancels.
      oHost.send('org-drag-clear');
      await oHost.next(m => m.event === 'ORG-DRAG-CLEARED');
      gA.send('drag-begin-zone shared-zone');
      const gTok1 = (await oWaitDrag(gA, 'zone', 'shared-zone', 'granted')).token;
      await oWaitDrag(gObs, 'zone', 'shared-zone', 'granted');
      const hGrant = await oWaitHostEvent(e => e.status === 'granted' && e.token === gTok1);
      assert.equal(hGrant.peerId, ogA.ready.deviceId);
      assert.equal(hGrant.targetKind, 'zone');
      // Organizer cannot steal occupied zone or its child.
      oHost.send('org-drag-begin-zone shared-zone');
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).ok, 'false');
      oHost.send(`org-drag-begin-item ${oChild1Id}`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).ok, 'false');
      // Guest preview arrives on host dragHandler and updates host derived child displayPosition.
      gA.send(`drag-preview ${gTok1} 150.5 120.25`);
      assert.equal((await gA.next(m => m.event === 'PREVIEW-SENT')).ok, true);
      const hPrev = await oWaitHostEvent(e => e.status === 'preview' && e.token === gTok1);
      assert.deepEqual([hPrev.x, hPrev.y], [150.5, 120.25]);
      oHost.send(`org-display-item ${oChild1Id}`);
      const hChildDisp = await oHost.next(m => m.event === 'ORG-DISPLAY-ITEM');
      assert.equal(Number(hChildDisp.x), 150.5 + 20.5);
      assert.equal(Number(hChildDisp.y), 120.25 + 30.25);
      gA.send(`drag-cancel ${gTok1}`);
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'zone', 'shared-zone', 'released')));
      await oWaitHostEvent(e => e.status === 'released' && e.token === gTok1);
      await oCheckCounts('Phase 6.2 guest->organizer');
      console.log('PASS Phase 6.2: guest holds zone, organizer denied, host sees preview & derived child');

      // 6.3 Contention order 2: Organizer drags loose card, nested child & zone; guests see granted/preview/released.
      oHost.send(`org-drag-begin-item ${oLooseId}`);
      const orgLooseTok = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'card', oLooseId, 'granted')));
      gA.send(`drag-begin-item ${oLooseId}`);
      assert.equal((await oWaitDrag(gA, 'card', oLooseId, 'denied')).token, '0');
      oHost.send(`org-drag-preview ${orgLooseTok} 525.5 415.25`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      const lp = await oWaitDrag(gObs, 'card', oLooseId, 'preview');
      assert.deepEqual([lp.x, lp.y], [525.5, 415.25]);
      oHost.send(`org-drag-finish-item ${orgLooseTok} ${oLooseId} 530.5 420.25`);
      const orgLooseFin = await oHost.next(m => m.event === 'ORG-DRAG-FINISH');
      assert.equal(orgLooseFin.status, 'applied');
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'card', oLooseId, 'released')));
      oExpectedRev += 1n; oExpectedOpLog += 1n;
      await Promise.all([gA, gObs].map(async c => { c.send(`wait-rev ${oExpectedRev}`); await c.next(m => m.event === 'SYNCED'); }));

      // Organizer nested child drag.
      oHost.send(`org-drag-begin-item ${oChild1Id}`);
      const orgChildTok = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'card', oChild1Id, 'granted', 'shared-zone')));
      gA.send('drag-begin-zone shared-zone');
      assert.equal((await oWaitDrag(gA, 'zone', 'shared-zone', 'denied')).token, '0');
      oHost.send(`org-drag-preview ${orgChildTok} 135.25 145.5`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      const cp = await oWaitDrag(gObs, 'card', oChild1Id, 'preview', 'shared-zone');
      assert.deepEqual([cp.x, cp.y], [135.25, 145.5]);
      oHost.send(`org-drag-finish-item ${orgChildTok} ${oChild1Id} 140.25 150.5`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'applied');
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'card', oChild1Id, 'released', 'shared-zone')));
      oExpectedRev += 1n; oExpectedOpLog += 1n;
      await Promise.all([gA, gObs].map(async c => { c.send(`wait-rev ${oExpectedRev}`); await c.next(m => m.event === 'SYNCED'); }));
      await oCheckCounts('Phase 6.3 after organizer loose + child');
      console.log('PASS Phase 6.3: organizer loose card and nested child drag converged on guests');

      // 6.4 Organizer TTL expiry + late finish denied (0 writes).
      oHost.send('org-drag-begin-zone shared-zone');
      const expTok = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'zone', 'shared-zone', 'granted')));
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'zone', 'shared-zone', 'released')));
      oHost.send(`org-drag-finish-zone ${expTok} shared-zone 999 999`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'denied');
      await oCheckCounts('Phase 6.4 after organizer expiry');
      console.log('PASS Phase 6.4: organizer TTL expiry releases guests and denies late finish');

      // 6.5 Organizer 100-child bulk-zone move: 1 op, 1 zone_delta, 0 sync requests, 0 extra pages.
      const bulkBefore6 = await oCheckCounts('Phase 6.5 before');
      const bulkZone6 = bulkBefore6.zones.find(z => z.zone_id === 'bulk-zone');
      await oSleep(130);
      gA.send('stats');
      const preStatsA6 = await gA.next(m => m.event === 'STATS');
      gObs.send('stats');
      const preStatsObs6 = await gObs.next(m => m.event === 'STATS');

      oHost.send('org-drag-begin-zone bulk-zone');
      const orgBulkTok = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'zone', 'bulk-zone', 'granted')));
      oHost.send(`org-drag-preview ${orgBulkTok} -25.5 720.25`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      await oWaitDrag(gObs, 'zone', 'bulk-zone', 'preview');
      oHost.send(`org-drag-finish-zone ${orgBulkTok} bulk-zone -25.5 720.25`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'applied');
      await Promise.all([gA, gObs].map(c => oWaitDrag(c, 'zone', 'bulk-zone', 'released')));
      oExpectedRev += 1n; oExpectedOpLog += 1n;
      await Promise.all([gA, gObs].map(async c => { c.send(`wait-rev ${oExpectedRev}`); await c.next(m => m.event === 'SYNCED'); }));
      await oSleep(130);
      gA.send('stats');
      const postStatsA6 = await gA.next(m => m.event === 'STATS');
      gObs.send('stats');
      const postStatsObs6 = await gObs.next(m => m.event === 'STATS');
      for (const [label, pre, post] of [['OrgGuestA', preStatsA6, postStatsA6], ['OrgObserver', preStatsObs6, postStatsObs6]]) {
        assert.equal(post.zoneDeltas - pre.zoneDeltas, 1, `${label}: expected 1 zone_delta`);
        assert.equal(post.syncRequests - pre.syncRequests, 0, `${label}: expected 0 sync requests`);
        assert.equal(post.snapshotPages - pre.snapshotPages, 0, `${label}: expected 0 snapshot pages`);
      }
      const bulkAfter6 = await oCheckCounts('Phase 6.5 after');
      for (const orig of bulkBefore6.bulk) {
        const moved = bulkAfter6.bulk.find(i => i.item_id === orig.item_id);
        assert.equal(moved.x, -25.5 + (orig.x - bulkZone6.x));
        assert.equal(moved.y, 720.25 + (orig.y - bulkZone6.y));
        assert.equal(moved.revision, orig.revision);
      }
      console.log('PASS Phase 6.5: organizer 100-child bulk-zone move -> 1 op, 1 zone_delta, 0 extra pages');

      // 6.6 Pause / save / reopen: old token never matches new drag after reopen.
      await Promise.all([gA.stop(), gObs.stop()]);
      oHost.send('pause');
      await oHost.next(m => m.state === 'paused');
      oHost.send('save');
      await oHost.next(m => m.state === 'paused');
      oHost.send('restart');
      await oHost.next(m => m.url && m.pin);
      oHost.send('org-drag-begin-zone shared-zone');
      const afterRestartTok = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      assert.ok(BigInt(afterRestartTok) > BigInt(orgBulkTok), 'reopened host must issue strictly greater token');
      oHost.send(`org-drag-finish-zone ${orgBulkTok} shared-zone 50 50`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'denied');
      oHost.send(`org-drag-cancel ${afterRestartTok}`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-CANCEL')).ok, 'true');
      await oHost.stop();
      console.log('PASS Phase 6.6: reopen token floor prevents stale token reuse');
    } finally {
      clearTimeout(phase6Timer);
    }

    // Phase 7: live file availability sync over real loopback WebRTC (S4.2a).
    const phase7Timer = setTimeout(() => { killAll(); }, 60000);
    const fsTempDir = mkdtempSync(join(tmpdir(), 'dd-s42a-rtc-'));
    try {
      const sha256Hex = buf => createHash('sha256').update(buf).digest('hex');
      const orgContent = Buffer.from('organizer-loopback-file-content-v1');
      const g1Content = randomBytes(2 * 1024 * 1024 + 137); // multi-block binary, short final block
      const g1Mutated = Buffer.from(g1Content);
      g1Mutated[g1Mutated.length - 1] ^= 1;
      const g2Content = Buffer.from('guest-file-two-original-content-v1');
      const orgPath = join(fsTempDir, 'OrgDoc.txt');
      const g1Path = join(fsTempDir, 'GuestOne.txt');
      const g2Path = join(fsTempDir, 'GuestTwo.txt');
      const g2MovedPath = join(fsTempDir, 'GuestTwoMoved.txt');
      writeFileSync(orgPath, orgContent);
      writeFileSync(g1Path, g1Content);
      writeFileSync(g2Path, g2Content);
      const fixedTime = new Date(1735400000000);
      utimesSync(orgPath, fixedTime, fixedTime);
      utimesSync(g1Path, fixedTime, fixedTime);
      utimesSync(g2Path, fixedTime, fixedTime);
      const mtimeMs = Math.trunc(statSync(orgPath).mtimeMs);
      const g1MtimeMs = Math.trunc(statSync(g1Path).mtimeMs);
      const g2MtimeMs = Math.trunc(statSync(g2Path).mtimeMs);

      const ownerIdent = JSON.parse(execFileSync(process.argv[3], ['--gen-identity'], { encoding: 'utf8' }).trim());
      const receiverIdent = JSON.parse(execFileSync(process.argv[3], ['--gen-identity'], { encoding: 'utf8' }).trim());
      const fsHost = makeJsonClient(spawnTracked(process.argv[2], [String(tPort)]), 'fs-host');
      fsHost.send('seed-file-status ' + JSON.stringify({
        ownerDeviceId: ownerIdent.deviceId,
        ownerPublicKeyB64: ownerIdent.publicKeyB64,
        receiverDeviceId: receiverIdent.deviceId,
        receiverPublicKeyB64: receiverIdent.publicKeyB64,
        orgFilePath: orgPath,
        orgFileSha256: sha256Hex(orgContent),
        orgFileSize: orgContent.length,
        orgFileMtimeMs: mtimeMs,
        guestFile1Path: null,
        guestFile1Sha256: sha256Hex(g1Content),
        guestFile1Size: g1Content.length,
        guestFile2Sha256: sha256Hex(g2Content),
        guestFile2Size: g2Content.length,
      }));
      const fsSeed = await fsHost.next(m => m.event === 'FILE-STATUS-SEEDED');
      const baseRev = fsSeed.revision;
      const baseOpLog = fsSeed.opLogCount;

      const waitStatus = async (client, itemId, availability, state, reason) => {
        client.send(`wait-file-status ${itemId} ${availability} ${state} ${reason}`);
        const res = await client.next(m => m.event === 'FILE-STATUS-MATCHED' && m.itemId === itemId, 10000);
        assert.equal(res.availability, availability);
        assert.equal(res.verificationState, state);
        assert.equal(res.reason, reason);
        assert.equal(res.canStartTransfer, false, 'grant alone must not enable byte transfer');
        return res;
      };

      // 7.1 Connect Observer 1 and Legacy Guest (v1, no file_status_version).
      const obs1 = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), 'FS-Obs1');
      obs1.send(JSON.stringify({ url: fsSeed.url, pin: fsSeed.pin, name: 'FS-Obs1' }));
      const obs1Ready = await obs1.next(m => m.event === 'READY');
      assert.equal(obs1Ready.supportsFileStatus, true);

      const leg = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), 'FS-Legacy');
      leg.send(JSON.stringify({ url: fsSeed.url, pin: fsSeed.pin, name: 'FS-Legacy', legacyCatalogV1: true }));
      const legReady = await leg.next(m => m.event === 'READY');
      assert.equal(legReady.supportsFileStatus, false);
      assert.equal(legReady.fileAvailabilities['org-file-1'], 'offline');
      assert.equal(legReady.fileAvailabilities['guest-file-1'], 'offline');

      // Observer 1 sees organizer file verified and guest files offline.
      const orgVerified1 = await waitStatus(obs1, 'org-file-1', 'available', 'verified', 'available');
      assert.equal(orgVerified1.isOriginalVerified, true);
      await waitStatus(obs1, 'guest-file-1', 'owner_offline', 'not_applicable', 'owner_offline');
      await waitStatus(obs1, 'guest-file-2', 'owner_offline', 'not_applicable', 'owner_offline');
      console.log('PASS Phase 7.1: organizer verified locally without fake connection; legacy v1 sees offline');

      // 7.2 Connect Owner Guest via trusted resume with 2 local temp file bindings.
      const makeOwnerBindings = (p1, m1, p2, m2) => [
        {
          item_id: 'guest-file-1', space_id: fsSeed.spaceId, local_path: p1,
          volume_identifier: 'loopback-g-vol', volume_name: 'LoopbackGuest',
          expected_size_bytes: g1Content.length, expected_modified_at_ms: m1,
          verified_content_version: 'v1-g1', verified_sha256_hex: sha256Hex(g1Content),
          readable: true, last_checked_at_ms: 1735400000000,
        },
        {
          item_id: 'guest-file-2', space_id: fsSeed.spaceId, local_path: p2,
          volume_identifier: 'loopback-g-vol', volume_name: 'LoopbackGuest',
          expected_size_bytes: g2Content.length, expected_modified_at_ms: m2,
          verified_content_version: 'v1-g2', verified_sha256_hex: sha256Hex(g2Content),
          readable: true, last_checked_at_ms: 1735400000000,
        },
      ];
      const startOwner = async (label, bindings) => {
        const client = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), label);
        client.send(JSON.stringify({
          name: label,
          resumeOrigin: `http://127.0.0.1:${tPort}`,
          spaceId: fsSeed.spaceId,
          identityRecord: {
            device_id: ownerIdent.deviceId,
            private_key_pkcs8_b64: ownerIdent.privateKeyPkcs8B64,
          },
          bindings,
        }));
        const ready = await client.next(m => m.event === 'READY');
        assert.equal(ready.supportsFileStatus, true);
        return client;
      };

      const owner1 = await startOwner('FS-Owner1', makeOwnerBindings(g1Path, g1MtimeMs, g2Path, g2MtimeMs));
      await waitStatus(obs1, 'guest-file-1', 'available', 'verified', 'available');
      await waitStatus(obs1, 'guest-file-2', 'available', 'verified', 'available');
      console.log('PASS Phase 7.2: owner guest resumed and verified 2 originals live over WebRTC');

      // 7.3 Late-joining Observer 2 immediately receives full verified snapshot.
      const startReceiver = () => {
        const client = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), 'FS-Obs2');
        client.send(JSON.stringify({
          resumeOrigin: `http://127.0.0.1:${tPort}`, spaceId: fsSeed.spaceId, name: 'FS-Obs2',
          identityRecord: {
            device_id: receiverIdent.deviceId,
            private_key_pkcs8_b64: receiverIdent.privateKeyPkcs8B64,
          },
        }));
        return client;
      };
      let obs2 = startReceiver();
      const obs2Ready = await obs2.next(m => m.event === 'READY');
      await waitStatus(obs2, 'org-file-1', 'available', 'verified', 'available');
      await waitStatus(obs2, 'guest-file-1', 'available', 'verified', 'available');
      await waitStatus(obs2, 'guest-file-2', 'available', 'verified', 'available');
      console.log('PASS Phase 7.3: late-joining observer receives full current verified snapshot');

      // S4.3b: compare the two authenticated endpoints' views without printing grants or keys.
      const hostInfo = { deviceId: fsSeed.hostDeviceId, publicKeyHash: fsSeed.publicKeyHash };
      const ownerInfo = {
        deviceId: ownerIdent.deviceId,
        publicKeyHash: createHash('sha256').update(ownerIdent.publicKeyB64).digest('base64'),
      };
      const askTransfer = async (client, itemId) => {
        client.send(`request-transfer ${itemId}`);
        return (await client.next(m => m.event === 'TRANSFER-REQUEST')).transferId;
      };
      const checkTransfers = async (client, grants, ready) => {
        client.send('active-transfers');
        const list = await client.next(m => m.event === 'TRANSFER-LIST');
        assert.equal(list.ids, grants.sort().join(','), 'active grants');
        assert.equal(list.readyIds, ready.sort().join(','), 'authenticated direct WebRTC links');
      };
      const checkActive = (client, ...ids) => checkTransfers(client, ids, ids);
      // A coordinates B ↔ C, but must never open their direct connection itself.
      const checkCoordinator = (...ids) => checkTransfers(fsHost, ids, []);
      const cancelTransfer = async (client, id) => {
        client.send(`cancel-transfer ${id}`);
        await client.next(m => m.event === 'TRANSFER-CANCEL' && m.transferId === id);
      };
      const waitEnd = (client, id) => client.next(m => m.event === 'TRANSFER-END' && m.transferId === id);
      const checkGrant = async (requester, requesterInfo, owner, source, itemId, version) => {
        const id = await askTransfer(requester, itemId);
        assert.ok(id, 'verified original must permit a request');
        assert.equal(await askTransfer(requester, itemId), id, 'parallel request must reuse its ID');
        const [received, issued] = await Promise.all([requester, owner].map(async client => {
          const result = await client.next(m =>
            (m.event === 'TRANSFER-GRANT' || m.event === 'TRANSFER-END') && m.transferId === id);
          assert.equal(result.event, 'TRANSFER-GRANT', `grant for ${itemId} failed: ${result.reason}`);
          return result;
        }));
        for (const event of [received, issued]) {
          assert.equal(event.owner, source.deviceId);
          assert.equal(event.requester, requesterInfo.deviceId);
          assert.equal(event.organizer, hostInfo.deviceId);
          assert.equal(event.itemId, itemId);
          assert.equal(event.contentVersion, version);
        }
        assert.ok(received.signatureHash);
        assert.equal(received.signatureHash, issued.signatureHash, 'both parties receive the same signed grant');
        assert.equal(received.peerKeyHash, source.publicKeyHash);
        assert.equal(issued.peerKeyHash, requesterInfo.publicKeyHash);
        // Do not infer readiness from a signed grant or an open room channel.
        await Promise.all([requester, owner].map(async client => {
          const result = await client.next(m =>
            (m.event === 'DIRECT-READY' || m.event === 'TRANSFER-END') && m.transferId === id);
          assert.equal(result.event, 'DIRECT-READY', `direct link for ${itemId} failed: ${result.reason}`);
        }));
        return id;
      };
      assert.equal(await askTransfer(leg, 'org-file-1'), '', 'legacy must not send transfer requests');
      fsHost.send('short-lease');
      await fsHost.next(m => m.event === 'SHORT-LEASE');
      const firstId = await checkGrant(obs1, obs1Ready, owner1, ownerInfo, 'guest-file-1', 'v1-g1');
      await Promise.all([obs1, owner1].map(async client => {
        await client.next(m => m.event === 'TRANSFER-GRANT' && m.transferId === firstId);
        await client.next(m => m.event === 'DIRECT-READY' && m.transferId === firstId);
      }));
      console.log('PASS Phase 7.3 renewal: both peers authenticated again under the original transfer ID');
      await checkActive(obs1, firstId);
      await checkActive(owner1, firstId);
      await checkActive(obs2);
      obs2.send('stats');
      assert.equal((await obs2.next(m => m.event === 'STATS')).transferFrames, 0,
        'observer outside the pair receives no control frames');
      await cancelTransfer(obs2, firstId);
      await checkCoordinator(firstId);
      const secondId = await checkGrant(obs2, obs2Ready, owner1, ownerInfo, 'guest-file-2', 'v1-g2');
      assert.notEqual(secondId, firstId);
      await checkActive(obs1, firstId);
      await checkActive(obs2, secondId);
      await checkActive(owner1, firstId, secondId);
      await checkCoordinator(firstId, secondId);
      await checkActive(leg);
      await cancelTransfer(obs1, firstId);
      await Promise.all([waitEnd(obs1, firstId), waitEnd(owner1, firstId)]);
      await cancelTransfer(obs1, firstId);
      await checkActive(obs1);
      await checkActive(obs2, secondId);
      await checkActive(owner1, secondId);
      await checkCoordinator(secondId);
      await cancelTransfer(owner1, secondId);
      await Promise.all([waitEnd(owner1, secondId), waitEnd(obs2, secondId)]);
      await checkActive(fsHost);
      await checkActive(obs2);
      await checkActive(owner1);
      console.log('PASS Phase 7.3a: two direct guest pairs ready at both ends, host isolated, independent cancel by either side');

      const fromOrg = await checkGrant(obs1, obs1Ready, fsHost, hostInfo, 'org-file-1', 'v1-org');
      const toOrg = await checkGrant(fsHost, hostInfo, owner1, ownerInfo, 'guest-file-2', 'v1-g2');
      await checkActive(fsHost, fromOrg, toOrg);
      await checkActive(owner1, toOrg);
      await checkActive(obs1, fromOrg);
      const cappedId = await askTransfer(obs2, 'org-file-1');
      assert.ok(cappedId);
      assert.equal((await waitEnd(obs2, cappedId)).reason, 'denied', 'two concurrent grants per peer');
      await checkActive(obs2);
      await checkActive(fsHost, fromOrg, toOrg);
      fsHost.send('interrupt-direct ' + toOrg);
      await Promise.all([waitEnd(owner1, toOrg), waitEnd(fsHost, toOrg)]);
      console.log('PASS Phase 7.3 transport interruption: room and other grant stay active');
      await checkActive(owner1);
      await checkActive(fsHost, fromOrg);
      await checkActive(obs1, fromOrg);
      await cancelTransfer(obs1, fromOrg);
      await waitEnd(fsHost, fromOrg);
      await checkActive(fsHost);
      await checkActive(obs1);
      // The host has metadata only. Both streams below are between guest processes.
      const beginBytes = async (client, label, destination = join(fsTempDir, label)) => {
        client.send('download-file ' + JSON.stringify({
          label, destination, spaceId: fsSeed.spaceId, itemId: 'guest-file-1', version: 'v1-g1',
        }));
        const { transferId: id, partial } = await client.next(m => m.event === 'DOWNLOAD-START' && m.label === label);
        assert.ok(id, `${label} not accepted`);
        const progress = async min => {
          const event = await client.next(m => m.label === label &&
            ((m.event === 'DOWNLOAD-PROGRESS' && m.bytes >= min) || m.event === 'DOWNLOAD-INTERRUPTED' ||
             m.event === 'DOWNLOAD-COMPLETE' || m.event === 'DOWNLOAD-FAILED'));
          assert.equal(event.event, 'DOWNLOAD-PROGRESS', `${label} stopped before ${min} bytes`);
          assert.equal(event.total, g1Content.length);
          return event.bytes;
        };
        return { id, label, destination, partial, progress };
      };
      const pauseBytes = async (client, job) => {
        const bytes = await job.progress(64 * 1024);
        client.send(`pause-download ${job.id}`);
        await client.next(m => m.event === 'DOWNLOAD-PAUSED' && m.transferId === job.id);
        await waitEnd(owner1, job.id);
        const saved = statSync(job.partial).size;
        assert.ok(saved >= bytes && saved < g1Content.length);
        assert.equal(existsSync(job.destination), false);
        assert.ok(readFileSync(job.partial).equals(g1Content.subarray(0, saved)));
        return saved;
      };
      const paused = await beginBytes(obs2, 'pause');
      await paused.progress(1);
      await checkCoordinator(paused.id);
      assert.equal(await askTransfer(obs2, 'guest-file-1'), paused.id);
      const saved = await pauseBytes(obs2, paused);
      await checkActive(fsHost);
      await obs2.stop();
      obs2 = startReceiver();
      assert.equal((await obs2.next(m => m.event === 'READY')).deviceId, obs2Ready.deviceId);
      await waitStatus(obs2, 'guest-file-1', 'available', 'verified', 'available');
      const resumed = await beginBytes(obs2, 'resume', paused.destination);
      assert.notEqual(resumed.id, paused.id);
      assert.equal(resumed.partial, paused.partial);
      assert.equal(await resumed.progress(1), saved, 'resume must reuse the saved prefix');
      const complete = await obs2.next(m => m.label === 'resume' &&
        (m.event === 'DOWNLOAD-COMPLETE' || m.event === 'DOWNLOAD-INTERRUPTED' || m.event === 'DOWNLOAD-FAILED'));
      assert.equal(complete.event, 'DOWNLOAD-COMPLETE');
      assert.equal(complete.sha, sha256Hex(g1Content));
      assert.equal(sha256Hex(readFileSync(resumed.destination)), complete.sha);
      assert.equal(existsSync(resumed.partial), false);
      await waitEnd(owner1, resumed.id);
      await checkActive(fsHost);
      console.log(`PASS S4.6 guest → guest: pause at ${saved} B, receiver process restart, new grant, SHA-256 for ${g1Content.length} B`);

      const cancelled = await beginBytes(obs2, 'cancel');
      await cancelled.progress(64 * 1024);
      await cancelTransfer(obs2, cancelled.id);
      await waitEnd(owner1, cancelled.id);
      assert.equal(existsSync(cancelled.partial), false);
      assert.equal(existsSync(cancelled.destination), false);
      await checkActive(fsHost);
      console.log('PASS S4.6 cancel during payload removes partial and never publishes');

      const tampered = await beginBytes(obs2, 'tamper');
      await pauseBytes(obs2, tampered);
      const prefix = readFileSync(tampered.partial);
      prefix[0] ^= 1;
      writeFileSync(tampered.partial, prefix);
      const invalid = await beginBytes(obs2, 'tamper-resume', tampered.destination);
      assert.equal(await invalid.progress(1), prefix.length);
      await obs2.next(m => m.event === 'DOWNLOAD-FAILED' && m.label === invalid.label);
      await waitEnd(owner1, invalid.id);
      assert.equal(existsSync(invalid.destination), false);
      assert.equal(existsSync(invalid.partial), false);
      console.log('PASS S4.6 corrupted prefix rejected and removed before publication');

      const changed = await beginBytes(obs2, 'change-source');
      await changed.progress(64 * 1024);
      writeFileSync(g1Path, g1Mutated);
      utimesSync(g1Path, fixedTime, fixedTime);
      await obs2.next(m => m.event === 'DOWNLOAD-INTERRUPTED' && m.label === changed.label);
      await waitEnd(owner1, changed.id);
      assert.equal(existsSync(changed.destination), false);
      owner1.send('reverify guest-file-1');
      await owner1.next(m => m.event === 'REVERIFY-SENT');
      await waitStatus(obs1, 'guest-file-1', 'version_changed', 'failed', 'verification_failed');
      writeFileSync(g1Path, g1Content);
      utimesSync(g1Path, fixedTime, fixedTime);
      owner1.send('reverify guest-file-1');
      await owner1.next(m => m.event === 'REVERIFY-SENT');
      await waitStatus(obs1, 'guest-file-1', 'available', 'verified', 'available');
      console.log('PASS S4.6 same-size source changed during payload, no publication');

      const disconnectedJob = await beginBytes(obs1, 'disconnect');
      const disconnectId = disconnectedJob.id;
      await disconnectedJob.progress(64 * 1024);
      assert.notEqual(disconnectId, firstId);
      await checkCoordinator(disconnectId);
      console.log('PASS Phase 7.3b: concurrent direct links with organizer as owner and requester, independent cleanup');

      // 7.4 Disconnect Owner Guest -> both observers see owner_offline; org-file-1 stays verified; doc unchanged.
      await owner1.stop();
      await Promise.all([obs1, obs2].flatMap(c => [
        waitStatus(c, 'guest-file-1', 'owner_offline', 'not_applicable', 'owner_offline'),
        waitStatus(c, 'guest-file-2', 'owner_offline', 'not_applicable', 'owner_offline'),
        waitStatus(c, 'org-file-1', 'available', 'verified', 'available'),
      ]));
      fsHost.send('inspect-file-status');
      const afterDiscHost = await fsHost.next(m => m.event === 'FILE-STATUS-INSPECT');
      await waitEnd(obs1, disconnectId);
      await obs1.next(m => m.event === 'DOWNLOAD-INTERRUPTED' && m.label === disconnectedJob.label);
      assert.equal(existsSync(disconnectedJob.destination), false);
      await checkActive(obs1);
      await checkActive(fsHost);
      assert.equal(await askTransfer(obs1, 'guest-file-1'), '', 'offline owner cannot receive a request');
      assert.equal(afterDiscHost.opLogCount, baseOpLog, 'file status disconnect must not append to opLog');
      assert.equal(afterDiscHost.documentWrites, '0', 'file status disconnect must perform 0 doc writes');
      console.log('PASS Phase 7.4: owner disconnect marks guest files owner_offline with 0 opLog/doc writes');

      // 7.5 Mutate guest-file-1 on disk and reconnect Owner Guest -> version_changed vs available.
      writeFileSync(g1Path, g1Mutated);
      utimesSync(g1Path, fixedTime, fixedTime);
      const owner2 = await startOwner('FS-Owner2', makeOwnerBindings(g1Path, g1MtimeMs, g2Path, g2MtimeMs));
      await Promise.all([obs1, obs2].flatMap(c => [
        waitStatus(c, 'guest-file-1', 'version_changed', 'failed', 'verification_failed'),
        waitStatus(c, 'guest-file-2', 'available', 'verified', 'available'),
      ]));
      console.log('PASS Phase 7.5: reconnect detects mutated original as version_changed/failed');

      assert.equal(await askTransfer(obs1, 'guest-file-1'), '', 'mutated file cannot be requested');
      const movingId = await checkGrant(obs1, obs1Ready, owner2, ownerInfo, 'guest-file-2', 'v1-g2');

      await checkCoordinator(movingId);
      await checkActive(obs1, movingId);
      await checkActive(owner2, movingId);

      // 7.6 Remove/move guest-file-2 -> reverify -> file_moved/failed.
      writeFileSync(g2MovedPath, g2Content);
      utimesSync(g2MovedPath, fixedTime, fixedTime);
      unlinkSync(g2Path);
      owner2.send('reverify guest-file-2');
      await owner2.next(m => m.event === 'REVERIFY-SENT');
      await Promise.all([obs1, obs2].map(c =>
        waitStatus(c, 'guest-file-2', 'file_moved', 'failed', 'verification_failed')
      ));
      console.log('PASS Phase 7.6: missing original detected as file_moved/failed on reverify');

      await Promise.all([waitEnd(obs1, movingId), waitEnd(owner2, movingId)]);
      await checkActive(obs1);
      await checkActive(owner2);
      await checkActive(fsHost);
      console.log('PASS Phase 7.6a: owner disconnect and invalidation close direct links and clear grants, stale files blocked');

      // 7.7 Restore guest-file-1 content and relink guest-file-2 -> both recover to available/verified.
      writeFileSync(g1Path, g1Content);
      utimesSync(g1Path, fixedTime, fixedTime);
      owner2.send('reverify guest-file-1');
      await owner2.next(m => m.event === 'REVERIFY-SENT');
      owner2.send(`relink guest-file-2 ${g2MovedPath} loopback-g-vol LoopbackGuest v1-g2`);
      await owner2.next(m => m.event === 'RELINK-SENT');
      await Promise.all([obs1, obs2].flatMap(c => [
        waitStatus(c, 'guest-file-1', 'available', 'verified', 'available'),
        waitStatus(c, 'guest-file-2', 'available', 'verified', 'available'),
      ]));
      console.log('PASS Phase 7.7: restore + relink recovers both guest files to available/verified');

      const revokedJob = await beginBytes(obs1, 'revoke');
      const revokeId = revokedJob.id;
      await revokedJob.progress(1);
      assert.notEqual(revokeId, disconnectId);
      await checkCoordinator(revokeId);
      await checkActive(obs1, revokeId);
      await checkActive(owner2, revokeId);

      // 7.8 Check zero leaked private fields on observers & zero file-status frames on legacy v1 client.
      for (const [label, c] of [['FS-Obs1', obs1], ['FS-Obs2', obs2]]) {
        c.send('stats');
        const st = await c.next(m => m.event === 'STATS');
        assert.ok(st.fileStatusFrames > 0, `${label} must receive file status frames`);
        assert.equal(st.fileStatusLeaks, 0, `${label} must have 0 leaked private fields`);
      }
      leg.send('stats');
      const legStats = await leg.next(m => m.event === 'STATS');
      assert.equal(legStats.transferFrames, 0, 'legacy v1 receives no transfer frames');
      assert.equal(legStats.fileStatusFrames, 0, 'legacy v1 guest must receive 0 SPACE_FILE_STATUS_* frames');

      // 7.9 Revoke owner guest -> owner ends; invalidateAccess tombstones owner files (unpublished/item_deleted) while org-file-1 stays verified.
      const beforeRevoke = statSync(revokedJob.partial).size;
      assert.ok(beforeRevoke > 0 && beforeRevoke < g1Content.length);
      const startRevoke = performance.now();
      fsHost.send(`revoke-device ${ownerIdent.deviceId}`);
      await obs1.next(m => m.event === 'DOWNLOAD-INTERRUPTED' && m.label === revokedJob.label);
      const stopMs = performance.now() - startRevoke;
      const stoppedSize = statSync(revokedJob.partial).size;
      assert.ok(stoppedSize >= beforeRevoke && stoppedSize < g1Content.length);
      await fsHost.next(m => m.revoked === 'true');
      const ownerRevEnded = await owner2.next(m => m.event === 'ENDED');
      assert.ok(ownerRevEnded.code);
      await owner2.stop();
      fsHost.send('inspect-file-status');
      const afterRev = await fsHost.next(m => m.event === 'FILE-STATUS-INSPECT');
      const revMap = JSON.parse(afterRev.statusesJson);
      assert.equal(revMap['guest-file-1'].availability, 'unpublished');
      assert.equal(revMap['guest-file-1'].reason, 'item_deleted');
      assert.equal(revMap['guest-file-1'].isOriginalVerified, false);
      assert.equal(revMap['guest-file-1'].canStartTransfer, false);
      assert.equal(revMap['guest-file-2'].availability, 'unpublished');
      assert.equal(revMap['guest-file-2'].reason, 'item_deleted');
      assert.equal(revMap['guest-file-2'].isOriginalVerified, false);
      assert.equal(revMap['guest-file-2'].canStartTransfer, false);
      assert.equal(afterRev.documentWrites, '0', 'host status tracker performed 0 document writes');
      await Promise.all([obs1, obs2].flatMap(c => [
        waitStatus(c, 'guest-file-1', 'unpublished', 'not_applicable', 'item_deleted'),
        waitStatus(c, 'guest-file-2', 'unpublished', 'not_applicable', 'item_deleted'),
        waitStatus(c, 'org-file-1', 'available', 'verified', 'available'),
      ]));
      await waitEnd(obs1, revokeId);
      assert.equal(statSync(revokedJob.partial).size, stoppedSize, 'no writes after the interrupt callback');
      assert.equal(existsSync(revokedJob.destination), false);
      console.log(`PASS S4.6 revoke to receiver stop ${stopMs.toFixed(2)} ms, ${stoppedSize - beforeRevoke} residual bytes, 0 after stop`);
      await checkActive(obs1);
      await checkActive(fsHost);
      assert.equal(await askTransfer(obs1, 'guest-file-1'), '', 'revoked file cannot be requested');
      console.log('PASS Phase 7.9a: owner revocation tears down direct link and grant, no legacy transfer frames');
      await Promise.all([obs1.stop(), obs2.stop(), leg.stop(), fsHost.stop()]);
      console.log('PASS Phase 7.8-7.9: zero leaks, legacy isolation, revoke unpublishes owner files with 0 doc writes');
    } finally {
      clearTimeout(phase7Timer);
      rmSync(fsTempDir, { recursive: true, force: true });
    }
  } finally {
    killAll();
    clearTimeout(phaseTimer);
    await twoServer.stop();
  }
}
