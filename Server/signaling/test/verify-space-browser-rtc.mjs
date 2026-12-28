import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import assert from 'node:assert/strict';
import { createSignalingServer } from '../src/server.mjs';

function findChromeBinary() {
  const candidates = [
    process.env.CHROME_BIN,
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
  ].filter(Boolean);
  for (const bin of candidates) {
    if (existsSync(bin)) return bin;
  }
  throw new Error('No real Chromium/Chrome binary found (set CHROME_BIN to run browser interop)');
}

function makeJsonClient(proc, label) {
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
  createInterface({ input: proc.stdout }).on('line', line => {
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
}

class CDPClient {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.cspViolations = [];
    this.exceptions = [];
    this.consoleErrors = [];
    this.ready = new Promise((resolve, reject) => {
      this.ws.addEventListener('open', resolve, { once: true });
      this.ws.addEventListener('error', reject, { once: true });
    });
    this.ws.addEventListener('message', ev => {
      const msg = JSON.parse(String(ev.data));
      if (msg.id) {
        const entry = this.pending.get(msg.id);
        if (entry) {
          this.pending.delete(msg.id);
          if (msg.error) entry.reject(new Error(`CDP ${entry.method}: ${msg.error.message}`));
          else entry.resolve(msg.result);
        }
        return;
      }
      if (msg.method === 'Runtime.exceptionThrown') {
        const detail = msg.params?.exceptionDetails;
        this.exceptions.push(detail?.exception?.description || detail?.text || 'exception');
      } else if (msg.method === 'Runtime.consoleAPICalled' && msg.params?.type === 'error') {
        const text = (msg.params.args || []).map(a => a.value ?? a.description ?? '').join(' ');
        this.consoleErrors.push(text);
      } else if (msg.method === 'Log.entryAdded' && msg.params?.entry?.level === 'error') {
        const text = msg.params.entry.text || '';
        if (/content security policy|refused to/i.test(text)) this.cspViolations.push(text);
      }
    });
  }
  async send(method, params = {}, sessionId) {
    await this.ready;
    const id = this.nextId++;
    const payload = { id, method, params, ...(sessionId ? { sessionId } : {}) };
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP timeout on ${method}`));
      }, 20000);
      this.pending.set(id, {
        method,
        resolve: v => { clearTimeout(timer); resolve(v); },
        reject: e => { clearTimeout(timer); reject(e); },
      });
      this.ws.send(JSON.stringify(payload));
    });
  }
  async eval(expression, sessionId, awaitPromise = true) {
    const res = await this.send('Runtime.evaluate', {
      expression,
      awaitPromise,
      returnByValue: true,
    }, sessionId);
    if (res.exceptionDetails) {
      const desc = res.exceptionDetails.exception?.description || res.exceptionDetails.text || 'eval error';
      throw new Error(`Browser eval failed: ${desc}`);
    }
    return res.result?.value;
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

async function launchChrome(chromeBin, userDataDir) {
  const proc = spawn(chromeBin, [
    '--headless=new',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-extensions',
    '--disable-background-networking',
    '--remote-debugging-port=0',
    `--user-data-dir=${userDataDir}`,
    'about:blank',
  ], { stdio: ['ignore', 'ignore', 'pipe'] });
  const wsUrl = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('Chrome DevTools endpoint timed out')), 15000);
    const rl = createInterface({ input: proc.stderr });
    rl.on('line', line => {
      const m = /DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/\S+)/.exec(line);
      if (m) {
        clearTimeout(timer);
        resolve(m[1]);
      }
    });
    proc.once('exit', (code, signal) => {
      clearTimeout(timer);
      reject(new Error(`Chrome exited early (code=${code}, signal=${signal})`));
    });
  });
  return { proc, wsUrl };
}

const chromeBin = findChromeBinary();
const userDataDir = mkdtempSync(join(tmpdir(), 'dd-chrome-interop-'));
const server = createSignalingServer({ iceServers: [] });
const { port } = await server.start(0, '127.0.0.1');
const children = [];
let cdp;
let chromeProc;

const phaseTimer = setTimeout(() => {
  for (const p of children) if (p.exitCode === null && !p.signalCode) p.kill();
  if (chromeProc && chromeProc.exitCode === null && !chromeProc.signalCode) chromeProc.kill();
}, 90000);

try {
  const hostProc = spawn(process.argv[2], [String(port)], { stdio: ['pipe', 'pipe', 'inherit'] });
  children.push(hostProc);
  const host = makeJsonClient(hostProc, 'browser-host');

  host.send('seed-browser-rtc');
  const seed = await host.next(m => m.url && m.pin);
  const inviteUrl = new URL(seed.url);
  const spaceId = inviteUrl.pathname.split('/').pop();
  const inviteId = inviteUrl.searchParams.get('i');
  const secretB64 = inviteUrl.hash.slice(1);
  const pin = seed.pin;
  const childId = seed.childId;
  const hostDeviceId = seed.hostDeviceId;

  // Start real Swift peer (member) for bidirectional testing.
  const swiftProc = spawn(process.argv[3], ['--two-writer'], { stdio: ['pipe', 'pipe', 'inherit'] });
  children.push(swiftProc);
  const swift = makeJsonClient(swiftProc, 'SwiftPeer');
  swift.send(JSON.stringify({ url: seed.url, pin, name: 'SwiftPeer' }));
  const swiftReady = await swift.next(m => m.event === 'READY');
  assert.equal(swiftReady.supportsZoneCommands, true);

  // Launch real Chrome with disposable profile and zero security flags relaxed.
  const chrome = await launchChrome(chromeBin, userDataDir);
  chromeProc = chrome.proc;
  cdp = new CDPClient(chrome.wsUrl);
  await cdp.ready;

  // Helper to attach to a new tab, enable Page/Runtime/Log, and install CSP violation listener.
  async function openTab(url) {
    const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
    await cdp.send('Page.enable', {}, sessionId);
    await cdp.send('Runtime.enable', {}, sessionId);
    await cdp.send('Log.enable', {}, sessionId);
    await cdp.send('Page.addScriptToEvaluateOnNewDocument', {
      source: `
        window.__ddCspViolations = [];
        document.addEventListener('securitypolicyviolation', e => {
          window.__ddCspViolations.push(e.violatedDirective + ':' + e.blockedURI);
        });
      `,
    }, sessionId);
    const loaded = new Promise(resolve => {
      const onMsg = ev => {
        const msg = JSON.parse(String(ev.data));
        if (msg.sessionId === sessionId && msg.method === 'Page.loadEventFired') {
          cdp.ws.removeEventListener('message', onMsg);
          resolve();
        }
      };
      cdp.ws.addEventListener('message', onMsg);
    });
    await cdp.send('Page.navigate', { url }, sessionId);
    await loaded;
    return { targetId, sessionId };
  }

  async function assertCleanTab(sessionId, label) {
    const violations = await cdp.eval('window.__ddCspViolations || []', sessionId);
    assert.deepEqual(violations, [], `${label} had CSP violations: ${JSON.stringify(violations)}`);
  }

  const versionInfo = await cdp.send('Browser.getVersion');
  console.log(`Browser: ${versionInfo.product}`);

  // =========================================================================
  // Part 2A: Full unmodified space-app.js UI entry + live update from SwiftPeer
  // =========================================================================
  {
    const tab = await openTab(seed.url);
    await cdp.eval(`(async () => {
      const waitFor = (fn, ms = 10000) => new Promise((resolve, reject) => {
        const start = performance.now();
        const tick = () => {
          if (fn()) return resolve();
          if (performance.now() - start > ms) return reject(new Error('UI waitFor timeout'));
          setTimeout(tick, 30);
        };
        tick();
      });
      await waitFor(() => !document.getElementById('space-join-card').hidden);
      document.getElementById('guest-name-input').value = 'ChromeUI';
      document.getElementById('guest-pin-input').value = ${JSON.stringify(pin)};
      document.getElementById('space-join-btn').click();
      await waitFor(() => !document.getElementById('space-catalog-card').hidden && document.getElementById('space-role-badge').textContent === 'Member');
      await waitFor(() => {
        const text = document.body.textContent || '';
        return text.includes('ChildNote') && text.includes('LooseNote');
      });
      return true;
    })()`, tab.sessionId);

    // SwiftPeer moves shared-zone live; verify full space-app.js stays healthy and receives update.
    swift.send('move-zone 140 120');
    const mvRes = await swift.next(m => m.event === 'RESULT');
    assert.equal(mvRes.status, 'applied');
    assert.equal(mvRes.synced, true);
    const uiStatus = await cdp.eval(`({
      heading: document.getElementById('space-heading').textContent,
      role: document.getElementById('space-role-badge').textContent,
      errorHidden: document.getElementById('space-error-card').hidden,
      hasChild: document.body.textContent.includes('ChildNote'),
      hasLoose: document.body.textContent.includes('LooseNote'),
    })`, tab.sessionId);
    assert.equal(uiStatus.heading, 'Loopback');
    assert.equal(uiStatus.role, 'Member');
    assert.equal(uiStatus.errorHidden, true);
    assert.equal(uiStatus.hasChild, true);
    assert.equal(uiStatus.hasLoose, true);
    await assertCleanTab(tab.sessionId, 'Part 2A space-app.js');
    await cdp.send('Target.closeTarget', { targetId: tab.targetId });
    console.log('PASS Part 2A: full unmodified space-app.js joined, rendered v2 board, stayed clean on live Swift update');
  }

  // =========================================================================
  // Part 2B: Real Chrome WebSocket + WebCrypto + RTCPeerConnection + IndexedDB
  // using production /assets/space-join.js & /assets/space-catalog.js under strict CSP
  // =========================================================================
  const tabB = await openTab(`http://127.0.0.1:${port}/space/${spaceId}`);
  const boot = await cdp.eval(`(async () => {
    const joinMod = await import('/assets/space-join.js');
    const catMod = await import('/assets/space-catalog.js');
    const { connectCursorGuest } = await import('/assets/space-cursor.js');
    window.__dd = {
      joinMod, catMod,
      connectClient: async ({ spaceId, inviteId, secretB64, displayName, pin, remember = false, resume = false }) => {
        const wsProto = location.protocol === 'https:' ? 'wss:' : 'ws:';
        const ws = new WebSocket(wsProto + '//' + location.host + '/ws/v1/spaces');
        let join, rtcConfig, organizerId, role, pc, dc, reader, sender, latestCatalog;
        let cursors;
        const cursorEvents = [];
        let rememberPromise = Promise.resolve();
        let challenged;
        const candidates = [];
        const waiters = [];
        const resolveWaiters = () => {
          for (let i = waiters.length - 1; i >= 0; i--) {
            if (waiters[i].pred(latestCatalog)) {
              const w = waiters.splice(i, 1)[0];
              clearTimeout(w.t);
              w.resolve(latestCatalog);
            }
          }
        };
        let resolveReady, rejectReady;
        const readyPromise = new Promise((res, rej) => { resolveReady = res; rejectReady = rej; });
        const readyTimer = setTimeout(() => rejectReady(new Error('client connect timeout')), 15000);
        const closeAll = () => {
          clearTimeout(readyTimer);
          cursors?.close();
          sender?.reset();
          try { dc?.close(); } catch {}
          try { pc?.close(); } catch {}
          try { ws.close(); } catch {}
        };
        ws.addEventListener('message', async ev => {
          try {
            const msg = JSON.parse(ev.data);
            if (msg.type === 'CHALLENGE' && !challenged) {
              challenged = msg.nonce;
              if (resume) {
                const saved = await joinMod.loadDevice(spaceId);
                if (!saved) throw new Error('No remembered device in IndexedDB');
                join = await joinMod.buildSpaceResume(saved, msg.nonce);
              } else {
                join = await joinMod.buildSpaceJoin({ spaceId, inviteId, secretB64, nonce: msg.nonce, displayName, pin, remember });
              }
              ws.send(JSON.stringify(join));
            } else if (msg.type === 'SPACE_JOIN_PENDING' && join && msg.peerId === join.deviceId) {
              rtcConfig = { iceServers: msg.iceServers };
            } else if (msg.type === 'SPACE_ADMITTED' && !organizerId && rtcConfig && msg.peerId === join.deviceId) {
              organizerId = msg.organizerDeviceId;
              role = msg.role;
              if (remember && join.membership === 'enroll') {
                rememberPromise = joinMod.rememberDevice(join);
              }
              pc = new RTCPeerConnection(rtcConfig);
              pc.addEventListener('icecandidate', e => {
                if (e.candidate && ws.readyState === WebSocket.OPEN) {
                  ws.send(JSON.stringify({
                    type: 'SPACE_ICE_CANDIDATE', spaceId, toPeerId: organizerId,
                    candidate: e.candidate.candidate, sdpMid: e.candidate.sdpMid, sdpMLineIndex: e.candidate.sdpMLineIndex,
                  }));
                }
              });
              pc.addEventListener('datachannel', e => {
                dc = e.channel;
                dc.binaryType = 'arraybuffer';
                cursors = connectCursorGuest({
                  pc, selfId: join.deviceId, role, spaceId,
                  current: () => ws.readyState === WebSocket.OPEN && dc.readyState === 'open',
                  onCursor: event => cursorEvents.push(event),
                });
                const counters = { syncRequests: 0, snapshotPages: 0, catalogChanges: 0, zoneDeltas: 0, catalogBytes: 0 };
                const origSend = dc.send.bind(dc);
                reader = catMod.createCatalogReader(
                  frame => {
                    try {
                      const sentObj = JSON.parse(new TextDecoder().decode(frame));
                      if (sentObj.type === 'SPACE_SYNC_REQUEST') counters.syncRequests += 1;
                    } catch {}
                    origSend(frame);
                  },
                  catalog => {
                    latestCatalog = catalog;
                    cursors.sync(catalog);
                    sender?.onCatalogPublished(catalog);
                    resolveWaiters();
                    clearTimeout(readyTimer);
                    resolveReady({ role, deviceId: join.deviceId, revision: catalog.revision, supportsZone: reader.canSendZoneCommands() });
                  },
                  spaceId,
                  pc.sctp?.maxMessageSize || 65536,
                );
                sender = joinMod.createSpaceZoneSender({
                  getSession: () => (ws.readyState === WebSocket.OPEN && organizerId ? join : null),
                  getRole: () => role,
                  getChannel: () => dc,
                  getMaxMessageSize: () => pc.sctp?.maxMessageSize,
                  reader,
                });
                const start = () => reader.refresh();
                if (dc.readyState === 'open') start();
                else dc.addEventListener('open', start, { once: true });
                dc.addEventListener('message', dcEv => {
                  if (dcEv.data instanceof ArrayBuffer) {
                    try {
                      const msgObj = JSON.parse(new TextDecoder().decode(dcEv.data));
                      if (msgObj.type === 'SPACE_CATALOG_SNAPSHOT') {
                        counters.snapshotPages += 1;
                        counters.catalogBytes += dcEv.data.byteLength;
                      } else if (msgObj.type === 'SPACE_CATALOG_CHANGED') {
                        counters.catalogChanges += 1;
                        counters.catalogBytes += dcEv.data.byteLength;
                        if (msgObj.zone_delta) counters.zoneDeltas += 1;
                      }
                    } catch {}
                  }
                  const inner = reader.read(dcEv.data);
                  if (inner && inner.type === 'SPACE_ZONE_RESULT') {
                    sender.handleResult(inner, dc, dcEv.data instanceof ArrayBuffer ? dcEv.data.byteLength : Infinity);
                  }
                });
                dc.__ddCounters = counters;
              });
            } else if (msg.type === 'SPACE_OFFER' && pc && msg.fromPeerId === organizerId) {
              await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });
              for (const c of candidates.splice(0)) await pc.addIceCandidate(c);
              await pc.setLocalDescription(await pc.createAnswer());
              const sdp = pc.localDescription.sdp;
              const sig = await joinMod.signSpaceAnswer(join, challenged, sdp);
              ws.send(JSON.stringify({ type: 'SPACE_ANSWER', signature: sig, spaceId, toPeerId: organizerId, sdp }));
            } else if (msg.type === 'SPACE_ICE_CANDIDATE' && pc && msg.fromPeerId === organizerId) {
              const ice = { candidate: msg.candidate, sdpMid: msg.sdpMid, sdpMLineIndex: msg.sdpMLineIndex };
              if (pc.remoteDescription) await pc.addIceCandidate(ice);
              else candidates.push(ice);
            } else if (msg.type === 'SPACE_ACCESS_DENIED' || msg.type === 'SPACE_PEER_REVOKED') {
              clearTimeout(readyTimer);
              rejectReady(new Error(msg.type));
              closeAll();
            }
          } catch (err) {
            clearTimeout(readyTimer);
            rejectReady(err);
          }
        });
        const ready = await readyPromise;
        await rememberPromise;
        return {
          ready,
          cursors, cursorEvents,
          role: () => role,
          canSend: () => sender.canSend(),
          catalog: () => latestCatalog,
          stats: () => ({ ...(dc?.__ddCounters || {}) }),
          waitRev: target => {
            if (latestCatalog && BigInt(latestCatalog.revision) >= BigInt(target)) return Promise.resolve(latestCatalog);
            return new Promise((res, rej) => {
              const w = {
                pred: c => c && BigInt(c.revision) >= BigInt(target),
                resolve: res,
                t: setTimeout(() => rej(new Error('waitRev timeout for ' + target)), 10000),
              };
              waiters.push(w);
            });
          },
          send: async cmd => {
            const out = await sender.send(cmd);
            return {
              id: out.id, status: out.status, revision: out.revision, synced: out.synced,
            };
          },
          sendKeepPrepared: async cmd => {
            const out = await sender.send(cmd);
            window.__savedPrepared = out.prepared;
            return { id: out.id, status: out.status, revision: out.revision, synced: out.synced };
          },
          retry: async prepared => {
            const out = await sender.retry(prepared);
            return { id: out.id, status: out.status, revision: out.revision, synced: out.synced };
          },
          close: closeAll,
        };
      },
    };
    return true;
  })()`, tabB.sessionId);
  assert.equal(boot, true);

  // Connect real Chrome member with remember: true (IndexedDB non-extractable CryptoKey).
  const memberInfo = await cdp.eval(`(async () => {
    const c = await window.__dd.connectClient({
      spaceId: ${JSON.stringify(spaceId)},
      inviteId: ${JSON.stringify(inviteId)},
      secretB64: ${JSON.stringify(secretB64)},
      displayName: 'ChromeMember',
      pin: ${JSON.stringify(pin)},
      remember: true,
    });
    window.__member = c;
    return { ready: c.ready, canSend: c.canSend() };
  })()`, tabB.sessionId);
  assert.equal(memberInfo.ready.role, 'member');
  assert.equal(memberInfo.ready.supportsZone, true);
  assert.equal(memberInfo.canSend, true);

  // Exercise the production secondary channel in each direction before catalog edits.
  swift.send('cursor-ready');
  assert.equal((await swift.next(m => m.event === 'CURSOR-READY')).ok, true);
  const initialStats = await cdp.eval('window.__member.stats()', tabB.sessionId);
  await cdp.eval(`(async () => {
    const c = window.__member;
    if (c.catalog().cursor_version !== 1) throw new Error('missing cursor capability');
    for (let i = 0; i < 150; i++) {
      if (c.cursors.publish(80.25, -20.5)) return true;
      await new Promise(r => setTimeout(r, 20));
    }
    throw new Error('Chrome cursor channel unavailable');
  })()`, tabB.sessionId);
  const fromMember = e => e.event === 'CURSOR' && e.peerId === memberInfo.ready.deviceId;
  await swift.next(e => fromMember(e) && e.x === 80.25 && e.y === -20.5, 4000);
  swift.send('cursor -7.25 23.5');
  assert.equal((await swift.next(e => e.event === 'CURSOR-SENT')).ok, true);
  const waitChromeCursor = async hide => cdp.eval(`(async () => {
    const peerId = ${JSON.stringify(swiftReady.deviceId)};
    for (let i = 0; i < 100; i++) {
      const e = window.__member.cursorEvents.find(e => e.peer_id === peerId && !!e.hide === ${hide});
      if (e) return e;
      await new Promise(r => setTimeout(r, 20));
    }
    throw new Error('No cursor event from SwiftPeer');
  })()`, tabB.sessionId);
  const fromSwift = await waitChromeCursor(false);
  assert.equal(fromSwift.x, -7.25);
  assert.equal(fromSwift.y, 23.5);
  assert.equal(fromSwift.name, 'SwiftPeer');
  swift.send('cursor-hide');
  assert.equal((await swift.next(e => e.event === 'CURSOR-SENT')).ok, true);
  await waitChromeCursor(true);
  assert.equal(await cdp.eval('window.__member.cursors.hide()', tabB.sessionId), true);
  await swift.next(e => fromMember(e) && e.hide, 2000);
  assert.deepEqual(await cdp.eval('window.__member.stats()', tabB.sessionId), initialStats);
  console.log('PASS Chrome ↔ Swift live cursor positions and hides without catalog traffic');

  // Execute all 8 zone commands from real Chrome!
  const chromeCommands = [
    { action: 'create_zone', zone_id: 'ch-z-a', title: 'Chrome Alpha', board_position: { x: 20, y: 300, width: 320, height: 200, z_index: 10 } },
    { action: 'create_zone', zone_id: 'ch-z-b', title: 'Chrome Beta', board_position: { x: 400, y: 300, width: 320, height: 200, z_index: 11 } },
    { action: 'rename_zone', zone_id: 'ch-z-a', title: 'Chrome Alpha 2' },
    { action: 'move_zone', zone_id: 'ch-z-a', world_origin: { x: -40.5, y: 310.25 } },
    { action: 'put_item_in_zone', item_id: seed.looseId, target_zone_id: 'ch-z-a' },
    { action: 'move_canvas_item', item_id: seed.looseId, target_world_origin: { x: 15.25, y: 340.5 } },
    { action: 'transfer_item_zone', item_id: seed.looseId, source_zone_id: 'ch-z-a', target_zone_id: 'ch-z-b' },
    { action: 'extract_item_from_zone', item_id: seed.looseId, source_zone_id: 'ch-z-b' },
    { action: 'move_canvas_item', item_id: seed.looseId, target_world_origin: { x: 520.5, y: 120.25 } },
    { action: 'dissolve_zone', zone_id: 'ch-z-a' },
  ];
  let lastRev = 0n;
  for (const cmd of chromeCommands) {
    const out = await cdp.eval(`window.__member.send(${JSON.stringify(cmd)})`, tabB.sessionId);
    assert.equal(out.status, 'applied', `Chrome ${cmd.action} expected applied, got ${out.status}`);
    assert.equal(out.synced, true);
    lastRev = BigInt(out.revision);
  }
  // Explicit duplicate retry (capture prepared directly inside browser so Uint8Array stays intact).
  const dupTest = await cdp.eval(`window.__member.sendKeepPrepared({ action: 'rename_zone', zone_id: 'ch-z-b', title: 'Chrome Beta 2' })`, tabB.sessionId);
  assert.equal(dupTest.status, 'applied');
  host.send('inspect-browser-rtc');
  const beforeDupHost = await host.next(m => m.zonesJson !== undefined);
  const dupRetry = await cdp.eval(`window.__member.retry(window.__savedPrepared)`, tabB.sessionId);
  assert.equal(dupRetry.status, 'duplicate');
  assert.equal(dupRetry.revision, dupTest.revision);
  assert.equal(dupRetry.synced, true);
  host.send('inspect-browser-rtc');
  const afterDupHost = await host.next(m => m.zonesJson !== undefined);
  assert.equal(afterDupHost.opLogCount, beforeDupHost.opLogCount, 'duplicate retry must not add opLog entry');
  lastRev = BigInt(dupTest.revision);
  console.log('PASS Part 2B.1: real Chrome executed all 8 zone commands + exact-bytes duplicate retry');

  // Foreign rename_zone and dissolve_zone on Host's org-zone -> denied without revision!
  for (const foreignCmd of [
    { action: 'rename_zone', zone_id: 'org-zone', title: 'Chrome Hijack' },
    { action: 'dissolve_zone', zone_id: 'org-zone' },
  ]) {
    const out = await cdp.eval(`window.__member.send(${JSON.stringify(foreignCmd)})`, tabB.sessionId);
    assert.equal(out.status, 'denied');
    assert.equal(out.revision, undefined);
    assert.equal(out.synced, true);
  }
  host.send('inspect-browser-rtc');
  const hostAfterDenied = await host.next(m => m.zonesJson !== undefined);
  const zonesAfterDenied = JSON.parse(hostAfterDenied.zonesJson);
  assert.equal(zonesAfterDenied.find(z => z.zone_id === 'org-zone')?.title, 'Owner Zone');
  console.log('PASS Part 2B.2: foreign rename_zone & dissolve_zone denied without revision');

  // Verify SwiftPeer sees final Chrome edits.
  swift.send(`wait-rev ${lastRev}`);
  const swiftSynced = await swift.next(m => m.event === 'SYNCED');
  assert.equal(swiftSynced.revision, String(lastRev));

  // Bidirectional: SwiftPeer moves shared-zone -> Chrome observes live via zone_delta (0 snapshot pages past 50 ms ACK timer)!
  const preChromeMove = await cdp.eval(`window.__member.stats()`, tabB.sessionId);
  swift.send('stats');
  const preSwiftMove = await swift.next(m => m.event === 'STATS');
  assert.equal(await cdp.eval('window.__member.cursors.publish(31, 47)', tabB.sessionId), true);
  swift.send('move-zone 180 150');
  await swift.next(e => fromMember(e) && e.x === 31 && e.y === 47, 4000);
  const swMv = await swift.next(m => m.event === 'RESULT');
  assert.equal(swMv.status, 'applied');
  assert.equal(swMv.synced, true);
  lastRev = BigInt(swMv.revision);
  const chObserved = await cdp.eval(`(async () => {
    const c = await window.__member.waitRev(${JSON.stringify(String(lastRev))});
    await new Promise(r => setTimeout(r, 130));
    const z = c.zones.find(z => z.zone_id === 'shared-zone');
    return { revision: c.revision, x: z.board_x, y: z.board_y, stats: window.__member.stats() };
  })()`, tabB.sessionId);
  swift.send('stats');
  const postSwiftMove = await swift.next(m => m.event === 'STATS');
  assert.equal(chObserved.revision, String(lastRev));
  assert.equal(chObserved.x, 180);
  assert.equal(chObserved.y, 150);
  assert.equal(chObserved.stats.zoneDeltas - preChromeMove.zoneDeltas, 1, 'Chrome must receive 1 zone_delta from Swift move_zone');
  assert.equal(chObserved.stats.syncRequests - preChromeMove.syncRequests, 0, 'Chrome must send 0 SPACE_SYNC_REQUEST');
  assert.equal(chObserved.stats.snapshotPages - preChromeMove.snapshotPages, 0, 'Chrome must receive 0 snapshot pages');
  assert.equal(postSwiftMove.zoneDeltas - preSwiftMove.zoneDeltas, 1, 'Swift must receive 1 zone_delta for its own move_zone');
  assert.equal(postSwiftMove.syncRequests - preSwiftMove.syncRequests, 0, 'Swift must send 0 SPACE_SYNC_REQUEST');
  assert.equal(postSwiftMove.snapshotPages - preSwiftMove.snapshotPages, 0, 'Swift must receive 0 snapshot pages');

  // Chrome -> Swift move_zone also uses 1 zone_delta, 0 syncRequests, 0 snapshotPages past 50 ms timer!
  const preChrome2 = await cdp.eval(`window.__member.stats()`, tabB.sessionId);
  swift.send('stats');
  const preSwift2 = await swift.next(m => m.event === 'STATS');
  const chMv2 = await cdp.eval(`(async () => {
    const out = await window.__member.send({ action: 'move_zone', zone_id: 'shared-zone', world_origin: { x: 190.25, y: 155.5 } });
    await new Promise(r => setTimeout(r, 130));
    return { out, stats: window.__member.stats() };
  })()`, tabB.sessionId);
  assert.equal(chMv2.out.status, 'applied');
  assert.equal(chMv2.out.synced, true);
  lastRev = BigInt(chMv2.out.revision);
  swift.send(`wait-rev ${lastRev}`);
  const swObserved2 = await swift.next(m => m.event === 'SYNCED');
  assert.equal(swObserved2.zoneX, 190.25);
  assert.equal(swObserved2.zoneY, 155.5);
  swift.send('stats');
  const postSwift2 = await swift.next(m => m.event === 'STATS');
  assert.equal(chMv2.stats.zoneDeltas - preChrome2.zoneDeltas, 1, 'Chrome author must receive 1 zone_delta');
  assert.equal(chMv2.stats.syncRequests - preChrome2.syncRequests, 0, 'Chrome author must send 0 SPACE_SYNC_REQUEST');
  assert.equal(chMv2.stats.snapshotPages - preChrome2.snapshotPages, 0, 'Chrome author must receive 0 snapshot pages');
  assert.equal(postSwift2.zoneDeltas - preSwift2.zoneDeltas, 1, 'Swift reader must receive 1 zone_delta from Chrome move_zone');
  assert.equal(postSwift2.syncRequests - preSwift2.syncRequests, 0, 'Swift reader must send 0 SPACE_SYNC_REQUEST');
  assert.equal(postSwift2.snapshotPages - preSwift2.snapshotPages, 0, 'Swift reader must receive 0 snapshot pages');
  console.log('PASS Part 2B.3-delta: Chrome <-> Swift move_zone delivered 1 zone_delta, 0 sync requests, 0 snapshot pages (past 50 ms timer)');

  // Losing only the optional data channel must not break the following conflict test.
  assert.equal(await cdp.eval('window.__member.cursors.close(); window.__member.canSend()', tabB.sessionId), true);

  // Conflict: hold changes on SwiftPeer, Chrome moves shared-zone, SwiftPeer moves from stale base -> conflict!
  swift.send('hold-changes on');
  await swift.next(m => m.event === 'HOLD' && m.on === true);
  const chWin = await cdp.eval(`window.__member.send({ action: 'move_zone', zone_id: 'shared-zone', world_origin: { x: 210.5, y: 165.25 } })`, tabB.sessionId);
  assert.equal(chWin.status, 'applied');
  assert.equal(chWin.synced, true);
  lastRev = BigInt(chWin.revision);
  swift.send('move-zone 999 999');
  const swConflict = await swift.next(m => m.event === 'RESULT');
  assert.equal(swConflict.status, 'conflict');
  assert.equal(swConflict.revision, String(lastRev));
  swift.send('hold-changes off');
  await swift.next(m => m.event === 'HOLD' && m.on === false);
  swift.send(`wait-rev ${lastRev}`);
  const swConverged = await swift.next(m => m.event === 'SYNCED');
  assert.equal(swConverged.zoneX, 210.5);
  assert.equal(swConverged.zoneY, 165.25);
  assert.equal(swConverged.childAuthor, hostDeviceId);
  console.log('PASS Part 2B.3: bidirectional Chrome <-> Swift live sync and stale-base conflict converged');

  // Viewer session in real Chrome (manual approval -> approve-viewer -> read works, write blocked).
  host.send('manual');
  await host.next(m => m.url && m.pin);
  const viewerPromise = cdp.eval(`(async () => {
    const v = await window.__dd.connectClient({
      spaceId: ${JSON.stringify(spaceId)},
      inviteId: ${JSON.stringify(inviteId)},
      secretB64: ${JSON.stringify(secretB64)},
      displayName: 'ChromeViewer',
      pin: ${JSON.stringify(pin)},
      remember: false,
    });
    let threw = false;
    try { await v.send({ action: 'dissolve_zone', zone_id: 'shared-zone' }); } catch { threw = true; }
    const res = { role: v.ready.role, canSend: v.canSend(), cursorSent: v.cursors.publish(1, 2), threw, zoneCount: v.catalog().zones.length };
    v.close();
    return res;
  })()`, tabB.sessionId);
  host.send('approve-viewer');
  await host.next(m => m.url && m.pin);
  const viewerRes = await viewerPromise;
  assert.equal(viewerRes.role, 'viewer');
  assert.equal(viewerRes.canSend, false);
  assert.equal(viewerRes.cursorSent, false);
  assert.equal(viewerRes.threw, true);
  assert.ok(viewerRes.zoneCount >= 2);
  host.send('auto');
  await host.next(m => m.url && m.pin);
  console.log('PASS Part 2B.4: real Chrome viewer reads v2 catalog and cannot send zone commands');

  // Trusted reconnect via real IndexedDB (no PIN) succeeds and writes; fresh temporary reconnect rejects old prepared!
  await cdp.eval(`window.__member.close(); true`, tabB.sessionId);
  const resumed = await cdp.eval(`(async () => {
    const r = await window.__dd.connectClient({
      spaceId: ${JSON.stringify(spaceId)},
      displayName: 'ChromeMember',
      resume: true,
    });
    const out = await r.send({ action: 'move_zone', zone_id: 'shared-zone', world_origin: { x: 230.25, y: 175.5 } });
    const res = { role: r.ready.role, status: out.status, synced: out.synced, revision: out.revision };
    r.close();
    return res;
  })()`, tabB.sessionId);
  assert.equal(resumed.role, 'member');
  assert.equal(resumed.status, 'applied');
  assert.equal(resumed.synced, true);
  lastRev = BigInt(resumed.revision);

  const freshTemp = await cdp.eval(`(async () => {
    const f = await window.__dd.connectClient({
      spaceId: ${JSON.stringify(spaceId)},
      inviteId: ${JSON.stringify(inviteId)},
      secretB64: ${JSON.stringify(secretB64)},
      displayName: 'ChromeTemp2',
      pin: ${JSON.stringify(pin)},
      remember: false,
    });
    let rejected = false;
    try { await f.retry(window.__savedPrepared); } catch { rejected = true; }
    const res = { role: f.ready.role, rejected, revision: f.ready.revision };
    f.close();
    return res;
  })()`, tabB.sessionId);
  assert.equal(freshTemp.role, 'member');
  assert.equal(freshTemp.rejected, true);
  assert.ok(BigInt(freshTemp.revision) >= lastRev);
  await assertCleanTab(tabB.sessionId, 'Part 2B');
  assert.deepEqual(cdp.cspViolations, [], `CDP CSP violations: ${JSON.stringify(cdp.cspViolations)}`);
  assert.deepEqual(cdp.exceptions, [], `Uncaught browser exceptions: ${JSON.stringify(cdp.exceptions)}`);
  console.log('PASS Part 2B.5: trusted IndexedDB resume wrote cleanly; new temp identity rejected old retry; zero CSP violations');

  await swift.stop();
  await host.stop();
} finally {
  clearTimeout(phaseTimer);
  cdp?.close();
  if (chromeProc && chromeProc.exitCode === null && !chromeProc.signalCode) {
    const exited = once(chromeProc, 'exit');
    chromeProc.kill();
    let killTimer;
    await Promise.race([
      exited,
      new Promise(r => { killTimer = setTimeout(() => { try { chromeProc.kill('SIGKILL'); } catch {} r(); }, 3000); }),
    ]);
    clearTimeout(killTimer);
  }
  for (const p of children) if (p.exitCode === null && !p.signalCode) p.kill();
  await server.stop();
  rmSync(userDataDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
}
