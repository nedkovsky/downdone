import { spawn, execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync, writeFileSync, unlinkSync, statSync, utimesSync } from 'node:fs';
import { createHash } from 'node:crypto';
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
}, 180000);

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

    // Attach listener to production space-app.js CustomEvent('space-drag') and verify Swift drag events arrive cleanly without writes.
    await cdp.eval(`(() => {
      window.__ddDragEvents = [];
      document.getElementById('space-board-container').addEventListener('space-drag', ev => {
        window.__ddDragEvents.push(ev.detail);
      });
      return true;
    })()`, tab.sessionId);
    host.send('inspect-browser-rtc');
    const pre2ADrag = await host.next(m => m.zonesJson !== undefined);
    swift.send(`wait-rev ${pre2ADrag.revision}`);
    await swift.next(m => m.event === 'SYNCED');
    swift.send('cursor-ready');
    assert.equal((await swift.next(m => m.event === 'CURSOR-READY')).ok, true);
    // Give production space-app.js a moment to finish DCEP cursor open and SPACE_DRAG_SUBSCRIBE.
    await new Promise(r => setTimeout(r, 150));
    const waitForBoardDrag = (status, token) => cdp.eval(`(async () => {
      for (let i = 0; i < 60; i++) {
        if (window.__ddDragEvents.some(e => e.status === ${JSON.stringify(status)} &&
            e.token === ${JSON.stringify(token)})) return true;
        await new Promise(r => setTimeout(r, 20));
      }
      return false;
    })()`, tab.sessionId);
    swift.send('drag-begin');
    const swift2AGrant = await swift.next(m => m.event === 'DRAG' && m.status === 'granted', 6000);
    // Grant and release use a different SCTP stream from previews.
    assert.ok(await waitForBoardDrag('granted', swift2AGrant.token));
    swift.send(`drag-preview ${swift2AGrant.token} 540.5 112.25`);
    assert.equal((await swift.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    assert.ok(await waitForBoardDrag('preview', swift2AGrant.token));
    swift.send(`drag-cancel ${swift2AGrant.token}`);
    await swift.next(m => m.event === 'DRAG' && m.status === 'released' && m.token === swift2AGrant.token, 6000);
    const uiDragEvents = await cdp.eval(`(async () => {
      for (let i = 0; i < 100; i++) {
        const list = window.__ddDragEvents;
        if (list.some(e => e.status === 'granted') &&
            list.some(e => e.status === 'preview') &&
            list.some(e => e.status === 'released')) {
          return list;
        }
        await new Promise(r => setTimeout(r, 25));
      }
      return window.__ddDragEvents;
    })()`, tab.sessionId);
    const uiGrant = uiDragEvents.find(e => e.status === 'granted' && e.token === swift2AGrant.token);
    const uiPreview = uiDragEvents.find(e => e.status === 'preview' && e.token === swift2AGrant.token);
    const uiRelease = uiDragEvents.find(e => e.status === 'released' && e.token === swift2AGrant.token);
    assert.ok(uiGrant, `space-app.js missing drag granted event: ${JSON.stringify(uiDragEvents)}`);
    assert.equal(uiGrant.item_id, seed.looseId);
    assert.deepEqual(uiPreview?.point, { x: 540.5, y: 112.25 });
    assert.ok(uiRelease, 'space-app.js missing drag released event');
    host.send('inspect-browser-rtc');
    const post2ADrag = await host.next(m => m.zonesJson !== undefined);
    assert.equal(post2ADrag.opLogCount, pre2ADrag.opLogCount, 'drag preview/cancel must not write opLog');

    // Also verify unmodified space-app.js receives Swift zone drag and nested-card drag.
    const uiChild = JSON.parse(post2ADrag.itemsJson).find(i => i.title === 'ChildNote');
    assert.ok(uiChild, 'ChildNote missing from seeded browser RTC room');
    swift.send('drag-begin-zone shared-zone');
    const swift2AZoneGrant = await swift.next(
      m => m.event === 'DRAG' && m.targetKind === 'zone' && m.targetId === 'shared-zone' && m.status === 'granted',
      6000,
    );
    assert.ok(await waitForBoardDrag('granted', swift2AZoneGrant.token));
    swift.send(`drag-preview ${swift2AZoneGrant.token} 125.5 118.25`);
    assert.equal((await swift.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    assert.ok(await waitForBoardDrag('preview', swift2AZoneGrant.token));
    swift.send(`drag-cancel ${swift2AZoneGrant.token}`);
    await swift.next(m => m.event === 'DRAG' && m.status === 'released' && m.token === swift2AZoneGrant.token, 6000);
    assert.ok(await waitForBoardDrag('released', swift2AZoneGrant.token));

    swift.send(`drag-begin-item ${uiChild.item_id}`);
    const swift2AChildGrant = await swift.next(
      m => m.event === 'DRAG' && m.targetKind === 'card' && m.targetId === uiChild.item_id &&
        m.zoneId === 'shared-zone' && m.status === 'granted',
      6000,
    );
    assert.ok(await waitForBoardDrag('granted', swift2AChildGrant.token));
    swift.send(`drag-preview ${swift2AChildGrant.token} 135.25 144.5`);
    assert.equal((await swift.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    assert.ok(await waitForBoardDrag('preview', swift2AChildGrant.token));
    swift.send(`drag-cancel ${swift2AChildGrant.token}`);
    await swift.next(m => m.event === 'DRAG' && m.status === 'released' && m.token === swift2AChildGrant.token, 6000);
    assert.ok(await waitForBoardDrag('released', swift2AChildGrant.token));

    const uiExtendedEvents = await cdp.eval('window.__ddDragEvents', tab.sessionId);
    const uiZoneGrant = uiExtendedEvents.find(e => e.status === 'granted' && e.token === swift2AZoneGrant.token);
    const uiZonePrev = uiExtendedEvents.find(e => e.status === 'preview' && e.token === swift2AZoneGrant.token);
    const uiChildGrant = uiExtendedEvents.find(e => e.status === 'granted' && e.token === swift2AChildGrant.token);
    const uiChildPrev = uiExtendedEvents.find(e => e.status === 'preview' && e.token === swift2AChildGrant.token);
    assert.equal(uiZoneGrant?.target_kind, 'zone');
    assert.equal(uiZoneGrant?.target_id, 'shared-zone');
    assert.deepEqual(uiZonePrev?.point, { x: 125.5, y: 118.25 });
    assert.equal(uiChildGrant?.target_kind, 'card');
    assert.equal(uiChildGrant?.target_id, uiChild.item_id);
    assert.equal(uiChildGrant?.zone_id, 'shared-zone');
    assert.deepEqual(uiChildPrev?.point, { x: 135.25, y: 144.5 });
    host.send('inspect-browser-rtc');
    const post2AExtended = await host.next(m => m.zonesJson !== undefined);
    assert.equal(post2AExtended.opLogCount, pre2ADrag.opLogCount, 'zone/child drag preview/cancel must not write opLog');
    console.log('PASS Part 2A-drag: unmodified space-app.js received Swift loose, zone, and nested-card granted, preview, released with 0 writes');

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
    const dragMod = await import('/assets/space-drag.js');
    window.__dd = {
      joinMod, catMod, dragMod,
      connectClient: async ({ spaceId, inviteId, secretB64, displayName, pin, remember = false, resume = false }) => {
        const wsProto = location.protocol === 'https:' ? 'wss:' : 'ws:';
        const ws = new WebSocket(wsProto + '//' + location.host + '/ws/v1/spaces');
        let join, rtcConfig, organizerId, role, pc, dc, reader, sender, latestCatalog;
        let cursors, drags;
        let dropPreview = false;
        let droppedPreviews = 0;
        const cursorEvents = [];
        const dragEvents = [];
        const moveWaiters = new Map();
        const dragWaiters = [];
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
        const resolveDragWaiters = (ev) => {
          for (let i = dragWaiters.length - 1; i >= 0; i--) {
            if (dragWaiters[i].pred(ev)) {
              const w = dragWaiters.splice(i, 1)[0];
              clearTimeout(w.t);
              w.resolve(ev);
            }
          }
        };
        let resolveReady, rejectReady;
        const readyPromise = new Promise((res, rej) => { resolveReady = res; rejectReady = rej; });
        const readyTimer = setTimeout(() => rejectReady(new Error('client connect timeout')), 15000);
        const closeAll = () => {
          clearTimeout(readyTimer);
          drags?.close();
          cursors?.close();
          sender?.reset();
          for (const w of moveWaiters.values()) { clearTimeout(w.t); w.reject(new Error('closed')); }
          moveWaiters.clear();
          for (const w of dragWaiters.splice(0)) { clearTimeout(w.t); w.reject(new Error('closed')); }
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
                const counters = { syncRequests: 0, snapshotPages: 0, catalogChanges: 0, zoneDeltas: 0, catalogBytes: 0, dragSubscribes: 0 };
                const origSend = dc.send.bind(dc);
                const sendControl = frame => {
                  if (ws.readyState !== WebSocket.OPEN || dc.readyState !== 'open') return false;
                  try {
                    const sentObj = JSON.parse(new TextDecoder().decode(frame));
                    if (sentObj.type === 'SPACE_DRAG_SUBSCRIBE') counters.dragSubscribes += 1;
                  } catch {}
                  origSend(frame);
                  return true;
                };
                cursors = connectCursorGuest({
                  pc, selfId: join.deviceId, role, spaceId,
                  current: () => ws.readyState === WebSocket.OPEN && dc.readyState === 'open',
                  onCursor: event => cursorEvents.push(event),
                  onMessage: data => (drags ? (drags.receivePreview(data) || dragMod.isDragPreviewFrame(data)) : false),
                  onDetach: () => drags?.reset(),
                });
                drags = dragMod.createDragGuest({
                  selfId: join.deviceId,
                  role: () => role,
                  spaceId,
                  current: () => ws.readyState === WebSocket.OPEN && dc.readyState === 'open',
                  sendControl,
                  sendPreview: bytes => {
                    if (dropPreview) {
                      dropPreview = false;
                      droppedPreviews += 1;
                      return true;
                    }
                    return cursors.sendUnordered(bytes);
                  },
                  isPreviewOpen: () => cursors.isOpen(),
                  isUnorderedAttached: () => cursors.isAttached(),
                  zoneDrag: true,
                  onDrag: event => {
                    dragEvents.push(event);
                    resolveDragWaiters(event);
                  },
                });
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
                    drags.sync(catalog);
                    sender?.onCatalogPublished(catalog);
                    resolveWaiters();
                    clearTimeout(readyTimer);
                    resolveReady({
                      role, deviceId: join.deviceId, revision: catalog.revision,
                      supportsZone: reader.canSendZoneCommands(),
                      supportsDrag: catalog.drag_version === 1,
                      supportsZoneDrag: catalog.zone_drag_version === 1,
                    });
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
                  canSendZoneDrag: () => drags?.zoneDragSubscribed() === true,
                });
                const start = () => reader.refresh();
                if (dc.readyState === 'open') start();
                else dc.addEventListener('open', start, { once: true });
                dc.addEventListener('message', dcEv => {
                  if (drags && (drags.receiveEvent(dcEv.data) || dragMod.isDragEventFrame(dcEv.data))) return;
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
                  } else if (inner && inner.type === 'SPACE_MOVE_RESULT') {
                    const waiter = moveWaiters.get(inner.id);
                    if (waiter) {
                      moveWaiters.delete(inner.id);
                      clearTimeout(waiter.t);
                      waiter.resolve(inner);
                    }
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
          cursors, cursorEvents, drags, dragEvents,
          role: () => role,
          canSend: () => sender.canSend(),
          catalog: () => latestCatalog,
          stats: () => ({ ...(dc?.__ddCounters || {}), droppedPreviews }),
          refresh: () => reader.refresh(),
          dragSubscribed: () => drags?.subscribed() ?? false,
          zoneDragSubscribed: () => drags?.zoneDragSubscribed() ?? false,
          dragPosition: itemOrId => drags?.displayPosition(itemOrId) ?? null,
          zoneDragPosition: zoneOrId => drags?.displayZonePosition(zoneOrId) ?? null,
          beginDrag: item => drags?.begin(item) ?? false,
          beginZoneDrag: zone => drags?.beginZone(zone) ?? false,
          previewDrag: (token, x, y) => drags?.preview(token, x, y) ?? false,
          cancelDrag: token => drags?.cancel(token) ?? false,
          armDropPreview: () => { dropPreview = true; },
          waitDrag: (status, itemId, token = null, fromIndex = 0, timeoutMs = 6000) => {
            for (let i = fromIndex; i < dragEvents.length; i++) {
              const e = dragEvents[i];
              if (e.status === status && e.item_id === itemId && (token === null || e.token === token)) {
                return Promise.resolve(e);
              }
            }
            return new Promise((resolve, reject) => {
              const w = {
                pred: e => e.status === status && e.item_id === itemId && (token === null || e.token === token),
                resolve,
                reject,
                t: setTimeout(() => {
                  const idx = dragWaiters.indexOf(w);
                  if (idx >= 0) dragWaiters.splice(idx, 1);
                  reject(new Error('waitDrag timeout for ' + status));
                }, timeoutMs),
              };
              dragWaiters.push(w);
            });
          },
          waitDragTarget: (status, targetKind, targetId, token = null, zoneId = undefined, fromIndex = 0, timeoutMs = 6000) => {
            const match = e => e.status === status && e.target_kind === targetKind && e.target_id === targetId &&
              (token === null || e.token === token) && (zoneId === undefined || e.zone_id === zoneId);
            for (let i = fromIndex; i < dragEvents.length; i++) {
              if (match(dragEvents[i])) return Promise.resolve(dragEvents[i]);
            }
            return new Promise((resolve, reject) => {
              const w = {
                pred: match,
                resolve,
                reject,
                t: setTimeout(() => {
                  const idx = dragWaiters.indexOf(w);
                  if (idx >= 0) dragWaiters.splice(idx, 1);
                  reject(new Error('waitDragTarget timeout for ' + status + ' ' + targetKind + ':' + targetId));
                }, timeoutMs),
              };
              dragWaiters.push(w);
            });
          },
          finishZoneDrag: async (zone, x, y, dragToken, expected = undefined) => {
            const out = await sender.finishDrag(
              { action: 'move_zone', zone_id: zone.zone_id, world_origin: { x, y } },
              dragToken,
              expected,
            );
            return { id: out.id, status: out.status, revision: out.revision, synced: out.synced };
          },
          finishItemDrag: async (item, x, y, dragToken, expected = undefined) => {
            const out = await sender.finishDrag(
              { action: 'move_canvas_item', item_id: item.item_id, target_world_origin: { x, y } },
              dragToken,
              expected,
            );
            return { id: out.id, status: out.status, revision: out.revision, synced: out.synced };
          },
          move: async (item, x, y, dragToken = undefined) => {
            const { id, frame } = await joinMod.buildSpaceMove(join, role, item, x, y, dragToken);
            const resPromise = new Promise((resolve, reject) => {
              const t = setTimeout(() => {
                moveWaiters.delete(id);
                reject(new Error('move timeout'));
              }, 10000);
              moveWaiters.set(id, { resolve, reject, t });
            });
            dc.send(frame);
            return resPromise;
          },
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
  console.log('PASS Part 2B.5: trusted IndexedDB resume wrote cleanly; new temp identity rejected old retry; zero CSP violations');

  // =========================================================================
  // Part 2C: Real Chrome <-> Swift live drag on LooseNote
  // Bidirectional motion, contention, viewer isolation, cancel, expiry + late
  // finish, lost preview, single commit, revision/opLog/convergence checks
  // =========================================================================
  const dragMemberInfo = await cdp.eval(`(async () => {
    const c = await window.__dd.connectClient({
      spaceId: ${JSON.stringify(spaceId)},
      inviteId: ${JSON.stringify(inviteId)},
      secretB64: ${JSON.stringify(secretB64)},
      displayName: 'ChromeDragMember',
      pin: ${JSON.stringify(pin)},
      remember: false,
    });
    window.__dragMember = c;
    return c.ready;
  })()`, tabB.sessionId);
  assert.equal(dragMemberInfo.role, 'member');
  assert.equal(dragMemberInfo.supportsDrag, true);

  host.send('manual');
  await host.next(m => m.url && m.pin);
  const viewerDragPromise = cdp.eval(`(async () => {
    const v = await window.__dd.connectClient({
      spaceId: ${JSON.stringify(spaceId)},
      inviteId: ${JSON.stringify(inviteId)},
      secretB64: ${JSON.stringify(secretB64)},
      displayName: 'ChromeDragViewer',
      pin: ${JSON.stringify(pin)},
      remember: false,
    });
    window.__dragViewer = v;
    return v.ready;
  })()`, tabB.sessionId);
  host.send('approve-viewer');
  await host.next(m => m.url && m.pin);
  const dragViewerInfo = await viewerDragPromise;
  assert.equal(dragViewerInfo.role, 'viewer');
  assert.equal(dragViewerInfo.supportsDrag, true);
  host.send('auto');
  await host.next(m => m.url && m.pin);

  // Sync all three participants to the latest revision so every peer has subscribed for this generation.
  host.send('inspect-browser-rtc');
  const dragBaseline = await host.next(m => m.zonesJson !== undefined);
  const baseRev = BigInt(dragBaseline.revision);
  const baseOpLog = BigInt(dragBaseline.opLogCount);
  const baseLoose = JSON.parse(dragBaseline.itemsJson).find(i => i.item_id === seed.looseId);
  const baseLooseRev = BigInt(baseLoose.revision);

  swift.send(`wait-rev ${dragBaseline.revision}`);
  await swift.next(m => m.event === 'SYNCED');
  swift.send('cursor-ready');
  assert.equal((await swift.next(m => m.event === 'CURSOR-READY')).ok, true);

  await cdp.eval(`(async () => {
    await window.__dragMember.waitRev(${JSON.stringify(dragBaseline.revision)});
    await window.__dragViewer.waitRev(${JSON.stringify(dragBaseline.revision)});
    for (let i = 0; i < 150; i++) {
      if (window.__dragMember.cursors.isOpen() && window.__dragViewer.cursors.isOpen() &&
          window.__dragMember.dragSubscribed() && window.__dragViewer.dragSubscribed()) return true;
      await new Promise(r => setTimeout(r, 20));
    }
    throw new Error('Chrome drag/cursor channels not ready');
  })()`, tabB.sessionId);
  // Brief settle for SPACE_DRAG_SUBSCRIBE frames to reach Swift host.
  await new Promise(r => setTimeout(r, 100));

  const inspectLoose = async () => {
    host.send('inspect-browser-rtc');
    const st = await host.next(m => m.zonesJson !== undefined);
    const items = JSON.parse(st.itemsJson);
    const loose = items.find(i => i.item_id === seed.looseId);
    return { revision: BigInt(st.revision), opLogCount: BigInt(st.opLogCount), loose };
  };
  const waitSwiftDrag = (status, token = null) => swift.next(
    m => m.event === 'DRAG' && m.itemId === seed.looseId && m.status === status && (token === null || m.token === token),
    6000,
  );
  const marks = async () => cdp.eval(`({
    m: window.__dragMember.dragEvents.length,
    v: window.__dragViewer.dragEvents.length,
  })`, tabB.sessionId);
  const viewerBeginBlocked = await cdp.eval(`(() => {
    const loose = window.__dragViewer.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)});
    return window.__dragViewer.beginDrag(loose);
  })()`, tabB.sessionId);
  assert.equal(viewerBeginBlocked, false);

  // 2C.1: Swift -> Chrome drag + contention + normal move blocked + preview + cancel (0 writes)
  {
    const idx = await marks();
    swift.send('drag-begin');
    const swGrant = await waitSwiftDrag('granted');
    const chGrants = await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${idx.m}),
      window.__dragViewer.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${idx.v}),
    ])`, tabB.sessionId);
    for (const g of chGrants) assert.equal(g.peer_id, swiftReady.deviceId);

    // Contention: Chrome member begin denied; normal SPACE_MOVE without token denied.
    const chContend = await cdp.eval(`(async () => {
      const m = window.__dragMember;
      const loose = m.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)});
      const fromIdx = m.dragEvents.length;
      if (!m.beginDrag(loose)) throw new Error('beginDrag returned false');
      const deniedEv = await m.waitDrag('denied', loose.item_id, '0', fromIdx);
      const bypassRes = await m.move(loose, 610, 110);
      return { deniedEv, bypassRes };
    })()`, tabB.sessionId);
    assert.equal(chContend.deniedEv.token, '0');
    assert.equal(chContend.bypassRes.status, 'denied');

    // Swift sends preview -> both Chrome member and viewer receive it while confirmed catalog is unchanged.
    const pIdx = await marks();
    swift.send(`drag-preview ${swGrant.token} 532.5 148.25`);
    assert.equal((await swift.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    const chPreviews = await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('preview', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${pIdx.m}),
      window.__dragViewer.waitDrag('preview', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${pIdx.v}),
    ]).then(evs => ({
      evs,
      posM: window.__dragMember.dragPosition(${JSON.stringify(seed.looseId)}),
      posV: window.__dragViewer.dragPosition(${JSON.stringify(seed.looseId)}),
      catX: window.__dragMember.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)}).board_x,
    }))`, tabB.sessionId);
    assert.deepEqual(chPreviews.evs[0].point, { x: 532.5, y: 148.25 });
    assert.deepEqual(chPreviews.evs[1].point, { x: 532.5, y: 148.25 });
    assert.equal(chPreviews.posM.x, 532.5);
    assert.equal(chPreviews.posV.y, 148.25);
    assert.equal(chPreviews.catX, baseLoose.x);

    // Swift cancels -> released on all 3, displayPosition rolled back, 0 writes.
    const rIdx = await marks();
    swift.send(`drag-cancel ${swGrant.token}`);
    await waitSwiftDrag('released', swGrant.token);
    const rollback = await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${rIdx.m}),
      window.__dragViewer.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${rIdx.v}),
    ]).then(() => ({
      posM: window.__dragMember.dragPosition(${JSON.stringify(seed.looseId)}),
      posV: window.__dragViewer.dragPosition(${JSON.stringify(seed.looseId)}),
    }))`, tabB.sessionId);
    assert.equal(rollback.posM.x, baseLoose.x);
    assert.equal(rollback.posM.dragging, false);
    assert.equal(rollback.posV.y, baseLoose.y);
    const afterCancel = await inspectLoose();
    assert.equal(afterCancel.opLogCount, baseOpLog);
    assert.equal(afterCancel.revision, baseRev);
    console.log('PASS Part 2C.1: Swift -> Chrome drag, contention, normal move denied, preview, cancel & rollback (0 writes)');
  }

  // 2C.2: Chrome -> Swift drag + contention + preview + host 2s expiry + late finish denied (0 writes)
  let oldChromeToken;
  {
    const idx = await marks();
    await cdp.eval(`(() => {
      const m = window.__dragMember;
      const loose = m.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)});
      if (!m.beginDrag(loose)) throw new Error('Chrome beginDrag failed');
      return true;
    })()`, tabB.sessionId);
    const swGrant = await waitSwiftDrag('granted');
    oldChromeToken = swGrant.token;
    const chGrants = await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(oldChromeToken)}, ${idx.m}),
      window.__dragViewer.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(oldChromeToken)}, ${idx.v}),
    ])`, tabB.sessionId);
    for (const g of chGrants) assert.equal(g.peer_id, dragMemberInfo.deviceId);

    // Contention from SwiftPeer -> denied with token "0".
    swift.send('drag-begin');
    assert.equal((await waitSwiftDrag('denied', '0')).token, '0');

    // Chrome sends preview -> SwiftPeer and ChromeDragViewer receive it.
    const pIdx = await marks();
    const sentPrev = await cdp.eval(`window.__dragMember.previewDrag(${JSON.stringify(oldChromeToken)}, -215.5, 91.25)`, tabB.sessionId);
    assert.equal(sentPrev, true);
    const swPrev = await waitSwiftDrag('preview', oldChromeToken);
    assert.equal(swPrev.x, -215.5);
    assert.equal(swPrev.y, 91.25);
    const vwPrev = await cdp.eval(
      `window.__dragViewer.waitDrag('preview', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(oldChromeToken)}, ${pIdx.v})`,
      tabB.sessionId,
    );
    assert.deepEqual(vwPrev.point, { x: -215.5, y: 91.25 });

    // Wait for host 2s expiry without cancel/finish.
    const rIdx = await marks();
    await waitSwiftDrag('released', oldChromeToken);
    const expiredRollback = await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(oldChromeToken)}, ${rIdx.m}),
      window.__dragViewer.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(oldChromeToken)}, ${rIdx.v}),
    ]).then(() => window.__dragMember.dragPosition(${JSON.stringify(seed.looseId)}))`, tabB.sessionId);
    assert.equal(expiredRollback.x, baseLoose.x);
    assert.equal(expiredRollback.dragging, false);

    // Late finish with expired token is denied by host and writes nothing.
    const lateRes = await cdp.eval(`(async () => {
      const m = window.__dragMember;
      const loose = m.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)});
      return m.move(loose, 900, 900, ${JSON.stringify(oldChromeToken)});
    })()`, tabB.sessionId);
    assert.equal(lateRes.status, 'denied');
    const afterExpiry = await inspectLoose();
    assert.equal(afterExpiry.opLogCount, baseOpLog);
    assert.equal(afterExpiry.revision, baseRev);
    console.log('PASS Part 2C.2: Chrome -> Swift drag, contention, preview, 2s expiry, late finish denied (0 writes)');
  }

  // 2C.3: Chrome -> Swift lost preview + single signed commit (1 write, convergence on all 3)
  {
    const idx = await marks();
    await cdp.eval(`(() => {
      const m = window.__dragMember;
      const loose = m.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)});
      if (!m.beginDrag(loose)) throw new Error('Chrome beginDrag failed');
      return true;
    })()`, tabB.sessionId);
    const swGrant = await waitSwiftDrag('granted');
    const newToken = swGrant.token;
    assert.notEqual(newToken, oldChromeToken);
    await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(newToken)}, ${idx.m}),
      window.__dragViewer.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(newToken)}, ${idx.v}),
    ])`, tabB.sessionId);

    // Drop intermediate preview frame, then commit to an independent final coordinate.
    const rIdx = await marks();
    const commit = await cdp.eval(`(async () => {
      const m = window.__dragMember;
      m.armDropPreview();
      const prevOk = m.previewDrag(${JSON.stringify(newToken)}, 640, 22);
      const loose = m.catalog().items.find(i => i.item_id === ${JSON.stringify(seed.looseId)});
      const res = await m.move(loose, 777.25, -44.5, ${JSON.stringify(newToken)});
      return { prevOk, res, dropped: m.stats().droppedPreviews };
    })()`, tabB.sessionId);
    assert.equal(commit.prevOk, true);
    assert.equal(commit.dropped, 1);
    assert.equal(commit.res.status, 'applied');
    await waitSwiftDrag('released', newToken);
    await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(newToken)}, ${rIdx.m}),
      window.__dragViewer.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(newToken)}, ${rIdx.v}),
    ])`, tabB.sessionId);

    const expectedRev = baseRev + 1n;
    const st1 = await inspectLoose();
    assert.equal(st1.revision, expectedRev);
    assert.equal(st1.opLogCount, baseOpLog + 1n);
    assert.equal(BigInt(st1.loose.revision), baseLooseRev + 1n);
    assert.equal(st1.loose.x, 777.25);
    assert.equal(st1.loose.y, -44.5);
    assert.equal(st1.loose.author, hostDeviceId);

    swift.send(`wait-rev ${expectedRev}`);
    const swSynced = await swift.next(m => m.event === 'SYNCED');
    assert.equal(swSynced.looseX, 777.25);
    assert.equal(swSynced.looseY, -44.5);
    assert.equal(BigInt(swSynced.looseRev), baseLooseRev + 1n);
    const chSynced = await cdp.eval(`Promise.all([
      window.__dragMember.waitRev(${JSON.stringify(String(expectedRev))}),
      window.__dragViewer.waitRev(${JSON.stringify(String(expectedRev))}),
    ]).then(cats => cats.map(c => c.items.find(i => i.item_id === ${JSON.stringify(seed.looseId)})))`, tabB.sessionId);
    for (const item of chSynced) {
      assert.equal(item.board_x, 777.25);
      assert.equal(item.board_y, -44.5);
      assert.equal(BigInt(item.item_revision), baseLooseRev + 1n);
      assert.equal(item.author_device_id, hostDeviceId);
    }
    console.log('PASS Part 2C.3: Chrome -> Swift lost preview + single write converged across all 3 peers');
  }

  // 2C.4: Swift -> Chrome lost preview + single signed commit (1 write, convergence on all 3)
  {
    const idx = await marks();
    swift.send('drag-begin');
    const swGrant = await waitSwiftDrag('granted');
    await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${idx.m}),
      window.__dragViewer.waitDrag('granted', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${idx.v}),
    ])`, tabB.sessionId);
    swift.send(`drag-drop-preview ${swGrant.token} 611 99`);
    assert.equal((await swift.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    await swift.next(m => m.event === 'PREVIEW-DROPPED');
    const rIdx = await marks();
    swift.send(`drag-finish ${swGrant.token} 812.5 64.25`);
    const mvSent = await swift.next(m => m.event === 'MOVE-SENT');
    const mvRes = await swift.next(m => m.event === 'MOVE-RESULT' && m.id === mvSent.id);
    assert.equal(mvRes.status, 'applied');
    await waitSwiftDrag('released', swGrant.token);
    await cdp.eval(`Promise.all([
      window.__dragMember.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${rIdx.m}),
      window.__dragViewer.waitDrag('released', ${JSON.stringify(seed.looseId)}, ${JSON.stringify(swGrant.token)}, ${rIdx.v}),
    ])`, tabB.sessionId);

    const expectedRev = baseRev + 2n;
    const st2 = await inspectLoose();
    assert.equal(st2.revision, expectedRev);
    assert.equal(st2.opLogCount, baseOpLog + 2n);
    assert.equal(BigInt(st2.loose.revision), baseLooseRev + 2n);
    assert.equal(st2.loose.x, 812.5);
    assert.equal(st2.loose.y, 64.25);
    assert.equal(st2.loose.author, hostDeviceId);

    const chSynced = await cdp.eval(`Promise.all([
      window.__dragMember.waitRev(${JSON.stringify(String(expectedRev))}),
      window.__dragViewer.waitRev(${JSON.stringify(String(expectedRev))}),
    ]).then(cats => cats.map(c => c.items.find(i => i.item_id === ${JSON.stringify(seed.looseId)})))`, tabB.sessionId);
    for (const item of chSynced) {
      assert.equal(item.board_x, 812.5);
      assert.equal(item.board_y, 64.25);
      assert.equal(BigInt(item.item_revision), baseLooseRev + 2n);
      assert.equal(item.author_device_id, hostDeviceId);
    }
    const subCounts = await cdp.eval(`({
      m: window.__dragMember.stats().dragSubscribes,
      v: window.__dragViewer.stats().dragSubscribes,
    })`, tabB.sessionId);
    // ChromeDragMember subscribes once on admission and once again after ChromeDragViewer admission bumps accessGeneration.
    assert.ok(subCounts.m === 1 || subCounts.m === 2, `unexpected Chrome member subscribe count: ${subCounts.m}`);
    assert.equal(subCounts.v, 1, 'Chrome viewer must subscribe once per generation');
    console.log('PASS Part 2C.4: Swift -> Chrome lost preview + single write converged across all 3 peers');
  }

  await cdp.eval(`window.__dragMember.close(); window.__dragViewer.close(); true`, tabB.sessionId);
  await assertCleanTab(tabB.sessionId, 'Part 2C');
  assert.deepEqual(cdp.cspViolations, [], `CDP CSP violations: ${JSON.stringify(cdp.cspViolations)}`);
  assert.deepEqual(cdp.exceptions, [], `Uncaught browser exceptions: ${JSON.stringify(cdp.exceptions)}`);
  console.log('PASS Part 2C: zero CSP violations and zero uncaught exceptions');

  await swift.stop();
  await host.stop();

  // =========================================================================
  // Part 2D: Real Chrome <-> Swift live zone & nested-card drags (zone_drag_version: 1)
  // Both contention orders, untokenized bypass denial, viewer refusal, zero-drift
  // derived child coords, 2s expiry + late finish, lost preview single-write commits,
  // and 100-child bulk-zone single zone_delta check.
  // =========================================================================
  {
    const spawnTracked = (bin, args) => {
      const p = spawn(bin, args, { stdio: ['pipe', 'pipe', 'inherit'] });
      children.push(p);
      return p;
    };
    const zHost = makeJsonClient(spawnTracked(process.argv[2], [String(port)]), 'zone-drag-host');
    zHost.send('seed-zone-drag');
    const zSeed = await zHost.next(m => m.url && m.pin);
    const zParsed = new URL(zSeed.url);
    const zSpaceId = zParsed.pathname.split('/').pop();
    const zInviteId = zParsed.searchParams.get('i');
    const zSecretB64 = zParsed.hash.slice(1);
    const zPin = zSeed.pin;
    const child1Id = zSeed.child1Id;
    const child2Id = zSeed.child2Id;

    const zSwift = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), 'zone-drag-swift');
    zSwift.send(JSON.stringify({ url: zSeed.url, pin: zPin, name: 'SwiftZonePeer' }));
    const zSwiftReady = await zSwift.next(m => m.event === 'READY');
    assert.equal(zSwiftReady.supportsZoneDrag, true);

    const zTab = tabB;
    const zMemberInfo = await cdp.eval(`(async () => {
      const m = await window.__dd.connectClient({
        spaceId: ${JSON.stringify(zSpaceId)},
        inviteId: ${JSON.stringify(zInviteId)},
        secretB64: ${JSON.stringify(zSecretB64)},
        displayName: 'ChromeZoneMember',
        pin: ${JSON.stringify(zPin)},
        remember: false,
      });
      window.__zm = m;
      return m.ready;
    })()`, zTab.sessionId);
    assert.equal(zMemberInfo.role, 'member');
    assert.equal(zMemberInfo.supportsZoneDrag, true);

    zHost.send('manual');
    await zHost.next(m => m.url && m.pin);
    const zViewerP = cdp.eval(`(async () => {
      const v = await window.__dd.connectClient({
        spaceId: ${JSON.stringify(zSpaceId)},
        inviteId: ${JSON.stringify(zInviteId)},
        secretB64: ${JSON.stringify(zSecretB64)},
        displayName: 'ChromeZoneViewer',
        pin: ${JSON.stringify(zPin)},
        remember: false,
      });
      window.__zv = v;
      return v.ready;
    })()`, zTab.sessionId);
    zHost.send('approve-viewer');
    await zHost.next(m => m.url && m.pin);
    const zViewerInfo = await zViewerP;
    assert.equal(zViewerInfo.role, 'viewer');
    assert.equal(zViewerInfo.supportsZoneDrag, true);
    zHost.send('auto');
    await zHost.next(m => m.url && m.pin);

    const inspectZ = async () => {
      zHost.send('inspect-zone-drag');
      const st = await zHost.next(m => m.bulkJson !== undefined);
      return {
        revision: BigInt(st.revision),
        opLogCount: BigInt(st.opLogCount),
        zones: JSON.parse(st.zonesJson),
        items: JSON.parse(st.itemsJson),
        bulk: JSON.parse(st.bulkJson),
      };
    };
    const zBase = await inspectZ();
    let zRev = zBase.revision;
    let zOpLog = zBase.opLogCount;
    const zShared0 = zBase.zones.find(z => z.zone_id === 'shared-zone');
    const zChild1_0 = zBase.items.find(i => i.item_id === child1Id);
    const zChild2_0 = zBase.items.find(i => i.item_id === child2Id);
    const zBulk0 = zBase.zones.find(z => z.zone_id === 'bulk-zone');

    zSwift.send(`wait-rev ${zRev}`);
    await zSwift.next(m => m.event === 'SYNCED');
    zSwift.send('cursor-ready');
    assert.equal((await zSwift.next(m => m.event === 'CURSOR-READY')).ok, true);
    await cdp.eval(`(async () => {
      await window.__zm.waitRev(${JSON.stringify(String(zRev))});
      await window.__zv.waitRev(${JSON.stringify(String(zRev))});
      for (let i = 0; i < 150; i++) {
        if (window.__zm.cursors.isOpen() && window.__zv.cursors.isOpen() &&
            window.__zm.zoneDragSubscribed() && window.__zv.zoneDragSubscribed()) return true;
        await new Promise(r => setTimeout(r, 20));
      }
      throw new Error('Chrome zone drag/cursor channels not ready');
    })()`, zTab.sessionId);
    await new Promise(r => setTimeout(r, 100));

    // 2D.0: Viewer cannot begin/finish zone or nested card drags; invalid drag_token rejected locally.
    const z0Check = await cdp.eval(`(async () => {
      const zv = window.__zv;
      const zm = window.__zm;
      const z = zv.catalog().zones.find(x => x.zone_id === 'shared-zone');
      const c = zv.catalog().items.find(x => x.item_id === ${JSON.stringify(child1Id)});
      let vFinishThrew = false;
      try { await zv.finishZoneDrag(z, 1, 2, '1'); } catch { vFinishThrew = true; }
      let badTokenThrew = false;
      try { await zm.finishZoneDrag(z, 1, 2, ''); } catch { badTokenThrew = true; }
      return {
        vBeginZone: zv.beginZoneDrag(z),
        vBeginChild: zv.beginDrag(c),
        vFinishThrew,
        badTokenThrew,
      };
    })()`, zTab.sessionId);
    assert.deepEqual(z0Check, { vBeginZone: false, vBeginChild: false, vFinishThrew: true, badTokenThrew: true });
    const zMarks = async () => cdp.eval('({ m: window.__zm.dragEvents.length, v: window.__zv.dragEvents.length })', zTab.sessionId);
    const waitZSwift = (kind, id, status, token = null, zoneId = undefined) => zSwift.next(
      m => m.event === 'DRAG' && m.targetKind === kind && m.targetId === id && m.status === status &&
        (token === null || m.token === token) && (zoneId === undefined || m.zoneId === zoneId),
      6000,
    );

    // 2D.1: Order A — zone drag blocks child grab & untokenized move_canvas_item (Swift -> Chrome, 0 writes).
    {
      const idx = await zMarks();
      zSwift.send('drag-begin-zone shared-zone');
      const g = await waitZSwift('zone', 'shared-zone', 'granted');
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('granted', 'zone', 'shared-zone', ${JSON.stringify(g.token)}, undefined, ${idx.m}),
        window.__zv.waitDragTarget('granted', 'zone', 'shared-zone', ${JSON.stringify(g.token)}, undefined, ${idx.v}),
      ])`, zTab.sessionId);
      const contend = await cdp.eval(`(async () => {
        const zm = window.__zm;
        const c = zm.catalog().items.find(x => x.item_id === ${JSON.stringify(child1Id)});
        const from = zm.dragEvents.length;
        if (!zm.beginDrag(c)) throw new Error('nested beginDrag failed');
        const denied = await zm.waitDragTarget('denied', 'card', c.item_id, '0', 'shared-zone', from);
        const bypass = await zm.send({ action: 'move_canvas_item', item_id: c.item_id, target_world_origin: { x: 200, y: 200 } });
        return { deniedToken: denied.token, bypassStatus: bypass.status };
      })()`, zTab.sessionId);
      assert.equal(contend.deniedToken, '0');
      assert.equal(contend.bypassStatus, 'denied');

      const pIdx = await zMarks();
      zSwift.send(`drag-preview ${g.token} 150.25 140.5`);
      assert.equal((await zSwift.next(m => m.event === 'PREVIEW-SENT')).ok, true);
      const prevObs = await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('preview', 'zone', 'shared-zone', ${JSON.stringify(g.token)}, undefined, ${pIdx.m}),
        window.__zv.waitDragTarget('preview', 'zone', 'shared-zone', ${JSON.stringify(g.token)}, undefined, ${pIdx.v}),
      ]).then(() => ({
        zoneM: window.__zm.zoneDragPosition('shared-zone'),
        childV: window.__zv.dragPosition(${JSON.stringify(child1Id)}),
        catZoneX: window.__zm.catalog().zones.find(x => x.zone_id === 'shared-zone').board_x,
      }))`, zTab.sessionId);
      assert.equal(prevObs.zoneM.x, 150.25);
      assert.equal(prevObs.zoneM.y, 140.5);
      assert.equal(prevObs.childV.x, 150.25 + (zChild1_0.x - zShared0.x));
      assert.equal(prevObs.childV.y, 140.5 + (zChild1_0.y - zShared0.y));
      assert.equal(prevObs.catZoneX, zShared0.x);

      const rIdx = await zMarks();
      zSwift.send(`drag-cancel ${g.token}`);
      await waitZSwift('zone', 'shared-zone', 'released', g.token);
      const back = await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('released', 'zone', 'shared-zone', ${JSON.stringify(g.token)}, undefined, ${rIdx.m}),
        window.__zv.waitDragTarget('released', 'zone', 'shared-zone', ${JSON.stringify(g.token)}, undefined, ${rIdx.v}),
      ]).then(() => ({
        zone: window.__zv.zoneDragPosition('shared-zone'),
        child: window.__zv.dragPosition(${JSON.stringify(child1Id)}),
      }))`, zTab.sessionId);
      assert.equal(back.zone.x, zShared0.x);
      assert.equal(back.zone.dragging, false);
      assert.equal(back.child.x, zChild1_0.x);
      const after1 = await inspectZ();
      assert.equal(after1.opLogCount, zOpLog);
      console.log('PASS Part 2D.1: Swift -> Chrome zone drag blocked child & untokenized write, derived child coords, cancelled cleanly (0 writes)');
    }

    // 2D.2: Order B — nested child drag blocks zone grab, 2s TTL expiry + late finish denied (Chrome -> Swift, 0 writes).
    {
      const idx = await zMarks();
      await cdp.eval(`(() => {
        const c = window.__zm.catalog().items.find(x => x.item_id === ${JSON.stringify(child1Id)});
        if (!window.__zm.beginDrag(c)) throw new Error('Chrome nested beginDrag failed');
        return true;
      })()`, zTab.sessionId);
      const g = await waitZSwift('card', child1Id, 'granted', null, 'shared-zone');
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('granted', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${idx.m}),
        window.__zv.waitDragTarget('granted', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${idx.v}),
      ])`, zTab.sessionId);
      zSwift.send('drag-begin-zone shared-zone');
      assert.equal((await waitZSwift('zone', 'shared-zone', 'denied', '0')).token, '0');

      const pIdx = await zMarks();
      assert.equal(await cdp.eval(`window.__zm.previewDrag(${JSON.stringify(g.token)}, 166.5, 177.25)`, zTab.sessionId), true);
      const swPrev = await waitZSwift('card', child1Id, 'preview', g.token, 'shared-zone');
      assert.deepEqual([swPrev.x, swPrev.y], [166.5, 177.25]);
      await cdp.eval(`window.__zv.waitDragTarget('preview', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${pIdx.v})`, zTab.sessionId);

      // Wait for host 2000 ms expiry -> released + rollback + late finish denied.
      const rIdx = await zMarks();
      await waitZSwift('card', child1Id, 'released', g.token, 'shared-zone');
      const rolled = await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('released', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${rIdx.m}),
        window.__zv.waitDragTarget('released', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${rIdx.v}),
      ]).then(() => window.__zv.dragPosition(${JSON.stringify(child1Id)}))`, zTab.sessionId);
      assert.equal(rolled.x, zChild1_0.x);
      assert.equal(rolled.dragging, false);
      const late = await cdp.eval(`(async () => {
        const c = window.__zm.catalog().items.find(x => x.item_id === ${JSON.stringify(child1Id)});
        return window.__zm.finishItemDrag(c, 222, 233, ${JSON.stringify(g.token)});
      })()`, zTab.sessionId);
      assert.equal(late.status, 'denied');
      assert.equal((await inspectZ()).opLogCount, zOpLog);
      console.log('PASS Part 2D.2: Chrome -> Swift nested child drag blocked zone, expired at 2s, late finish denied (0 writes)');
    }

    // 2D.3: Bidirectional lost-preview single-write commits & convergence across all 4 endpoints.
    {
      // Chrome -> Swift nested child commit
      const idx = await zMarks();
      await cdp.eval(`window.__zm.beginDrag(window.__zm.catalog().items.find(x => x.item_id === ${JSON.stringify(child1Id)}))`, zTab.sessionId);
      const g = await waitZSwift('card', child1Id, 'granted', null, 'shared-zone');
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('granted', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${idx.m}),
        window.__zv.waitDragTarget('granted', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${idx.v}),
      ])`, zTab.sessionId);
      const rIdx = await zMarks();
      const chRes = await cdp.eval(`(async () => {
        const zm = window.__zm;
        zm.armDropPreview();
        const prevOk = zm.previewDrag(${JSON.stringify(g.token)}, 180, 190);
        const c = zm.catalog().items.find(x => x.item_id === ${JSON.stringify(child1Id)});
        const res = await zm.finishItemDrag(c, 195.25, 205.5, ${JSON.stringify(g.token)});
        return { prevOk, res, dropped: zm.stats().droppedPreviews };
      })()`, zTab.sessionId);
      assert.equal(chRes.prevOk, true);
      assert.equal(chRes.dropped, 1);
      assert.equal(chRes.res.status, 'applied');
      assert.equal(chRes.res.synced, true);
      await waitZSwift('card', child1Id, 'released', g.token, 'shared-zone');
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('released', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${rIdx.m}),
        window.__zv.waitDragTarget('released', 'card', ${JSON.stringify(child1Id)}, ${JSON.stringify(g.token)}, 'shared-zone', ${rIdx.v}),
      ])`, zTab.sessionId);
      zRev += 1n; zOpLog += 1n;
      zSwift.send(`wait-rev ${zRev}`);
      await zSwift.next(m => m.event === 'SYNCED');
      await cdp.eval(`window.__zv.waitRev(${JSON.stringify(String(zRev))})`, zTab.sessionId);

      // Swift -> Chrome zone commit
      const idx2 = await zMarks();
      zSwift.send('drag-begin-zone shared-zone');
      const gz = await waitZSwift('zone', 'shared-zone', 'granted');
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('granted', 'zone', 'shared-zone', ${JSON.stringify(gz.token)}, undefined, ${idx2.m}),
        window.__zv.waitDragTarget('granted', 'zone', 'shared-zone', ${JSON.stringify(gz.token)}, undefined, ${idx2.v}),
      ])`, zTab.sessionId);
      zSwift.send(`drag-drop-preview ${gz.token} 210 110`);
      await zSwift.next(m => m.event === 'PREVIEW-DROPPED');
      const rIdx2 = await zMarks();
      zSwift.send(`drag-finish-zone ${gz.token} shared-zone 240.5 160.25`);
      const swRes = await zSwift.next(m => m.event === 'RESULT');
      assert.equal(swRes.status, 'applied');
      await waitZSwift('zone', 'shared-zone', 'released', gz.token);
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('released', 'zone', 'shared-zone', ${JSON.stringify(gz.token)}, undefined, ${rIdx2.m}),
        window.__zv.waitDragTarget('released', 'zone', 'shared-zone', ${JSON.stringify(gz.token)}, undefined, ${rIdx2.v}),
      ])`, zTab.sessionId);
      zRev += 1n; zOpLog += 1n;
      const after3 = await inspectZ();
      assert.equal(after3.revision, zRev);
      assert.equal(after3.opLogCount, zOpLog);
      const sz = after3.zones.find(z => z.zone_id === 'shared-zone');
      const c1 = after3.items.find(i => i.item_id === child1Id);
      const c2 = after3.items.find(i => i.item_id === child2Id);
      assert.deepEqual([sz.x, sz.y], [240.5, 160.25]);
      assert.equal(c1.x, 240.5 + (195.25 - zShared0.x));
      assert.equal(c1.y, 160.25 + (205.5 - zShared0.y));
      assert.equal(c2.x, 240.5 + (zChild2_0.x - zShared0.x));
      assert.equal(c2.y, 160.25 + (zChild2_0.y - zShared0.y));
      console.log('PASS Part 2D.3: bidirectional lost-preview single-write commits converged on host, Swift, Chrome member & viewer');
    }

    // 2D.4: bulk-zone with 100 children (Chrome -> Swift): zero-drift preview + 1 zone_delta, 0 sync requests, 0 pages.
    {
      await cdp.eval(`Promise.all([
        window.__zm.waitRev(${JSON.stringify(String(zRev))}),
        window.__zv.waitRev(${JSON.stringify(String(zRev))}),
      ])`, zTab.sessionId);
      zSwift.send(`wait-rev ${zRev}`);
      await zSwift.next(m => m.event === 'SYNCED');
      const preCh = await cdp.eval('({ m: window.__zm.stats(), v: window.__zv.stats() })', zTab.sessionId);
      zSwift.send('stats');
      const preSw = await zSwift.next(m => m.event === 'STATS');

      const idx = await zMarks();
      await cdp.eval(`window.__zm.beginZoneDrag(window.__zm.catalog().zones.find(x => x.zone_id === 'bulk-zone'))`, zTab.sessionId);
      const gb = await waitZSwift('zone', 'bulk-zone', 'granted');
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('granted', 'zone', 'bulk-zone', ${JSON.stringify(gb.token)}, undefined, ${idx.m}),
        window.__zv.waitDragTarget('granted', 'zone', 'bulk-zone', ${JSON.stringify(gb.token)}, undefined, ${idx.v}),
      ])`, zTab.sessionId);

      const pIdx = await zMarks();
      assert.equal(await cdp.eval(`window.__zm.previewDrag(${JSON.stringify(gb.token)}, -55.25, 742.5)`, zTab.sessionId), true);
      await waitZSwift('zone', 'bulk-zone', 'preview', gb.token);
      await cdp.eval(`window.__zv.waitDragTarget('preview', 'zone', 'bulk-zone', ${JSON.stringify(gb.token)}, undefined, ${pIdx.v})`, zTab.sessionId);
      const bulkPositions = await cdp.eval(`window.__zv.catalog().items
        .filter(i => i.zone_id === 'bulk-zone')
        .map(i => ({ item_id: i.item_id, pos: window.__zv.dragPosition(i.item_id) }))`, zTab.sessionId);
      assert.equal(bulkPositions.length, 100);
      for (const orig of zBase.bulk) {
        const entry = bulkPositions.find(e => e.item_id === orig.item_id);
        assert.equal(entry.pos.x, -55.25 + (orig.x - zBulk0.x));
        assert.equal(entry.pos.y, 742.5 + (orig.y - zBulk0.y));
      }
      assert.equal((await inspectZ()).opLogCount, zOpLog);

      const rIdx = await zMarks();
      const bRes = await cdp.eval(`(async () => {
        const z = window.__zm.catalog().zones.find(x => x.zone_id === 'bulk-zone');
        return window.__zm.finishZoneDrag(z, -55.25, 742.5, ${JSON.stringify(gb.token)});
      })()`, zTab.sessionId);
      assert.equal(bRes.status, 'applied');
      assert.equal(bRes.synced, true);
      await waitZSwift('zone', 'bulk-zone', 'released', gb.token);
      await cdp.eval(`Promise.all([
        window.__zm.waitDragTarget('released', 'zone', 'bulk-zone', ${JSON.stringify(gb.token)}, undefined, ${rIdx.m}),
        window.__zv.waitDragTarget('released', 'zone', 'bulk-zone', ${JSON.stringify(gb.token)}, undefined, ${rIdx.v}),
      ])`, zTab.sessionId);
      zRev += 1n; zOpLog += 1n;
      zSwift.send(`wait-rev ${zRev}`);
      await zSwift.next(m => m.event === 'SYNCED');
      await cdp.eval(`window.__zv.waitRev(${JSON.stringify(String(zRev))})`, zTab.sessionId);
      await new Promise(r => setTimeout(r, 130));
      const postCh = await cdp.eval('({ m: window.__zm.stats(), v: window.__zv.stats() })', zTab.sessionId);
      zSwift.send('stats');
      const postSw = await zSwift.next(m => m.event === 'STATS');
      for (const [label, pre, post] of [['ChromeMember', preCh.m, postCh.m], ['ChromeViewer', preCh.v, postCh.v], ['SwiftPeer', preSw, postSw]]) {
        assert.equal(post.zoneDeltas - pre.zoneDeltas, 1, `${label}: expected 1 zone_delta`);
        assert.equal(post.syncRequests - pre.syncRequests, 0, `${label}: expected 0 sync requests`);
        assert.equal(post.snapshotPages - pre.snapshotPages, 0, `${label}: expected 0 snapshot pages`);
      }
      const bulkAfter = await inspectZ();
      assert.equal(bulkAfter.opLogCount, zOpLog);
      for (const orig of zBase.bulk) {
        const moved = bulkAfter.bulk.find(i => i.item_id === orig.item_id);
        assert.equal(moved.x, -55.25 + (orig.x - zBulk0.x));
        assert.equal(moved.y, 742.5 + (orig.y - zBulk0.y));
        assert.equal(moved.revision, orig.revision);
      }
      console.log('PASS Part 2D.4: 100-child bulk-zone Chrome -> Swift drag: zero-drift preview, 1 op, 1 zone_delta, 0 snapshot pages on all 3 guests');
    }

    await cdp.eval('window.__zm.close(); window.__zv.close(); true', zTab.sessionId);
    await assertCleanTab(zTab.sessionId, 'Part 2D');
    assert.deepEqual(cdp.cspViolations, [], `Part 2D CSP violations: ${JSON.stringify(cdp.cspViolations)}`);
    assert.deepEqual(cdp.exceptions, [], `Part 2D uncaught exceptions: ${JSON.stringify(cdp.exceptions)}`);
    console.log('PASS Part 2D: zero CSP violations and zero uncaught exceptions');
    await zSwift.stop();
    await zHost.stop();

    // =========================================================================
    // Part 2E: Real Swift organizer drag <-> Real Chrome member & viewer
    // 0-guest drag survival, both contention orders, bidirectional previews,
    // derived child coords, expiry + late finish, 100-child bulk-zone delta.
    // =========================================================================
    const oHost = makeJsonClient(spawnTracked(process.argv[2], [String(port)]), 'org-browser-host');
    oHost.send('seed-zone-drag');
    const oSeed = await oHost.next(m => m.url && m.pin);
    const oParsed = new URL(oSeed.url);
    const oSpaceId = oParsed.pathname.split('/').pop();
    const oInviteId = oParsed.searchParams.get('i');
    const oSecretB64 = oParsed.hash.slice(1);
    const oPin = oSeed.pin;
    const oHostId = oSeed.hostDeviceId;
    const oChild1Id = oSeed.child1Id;
    const oLooseId = oSeed.looseId;
    let oRev = BigInt(oSeed.revision);
    let oOpLog = BigInt(oSeed.opLogCount);

    const oInspect = async () => {
      oHost.send('inspect-zone-drag');
      const s = await oHost.next(m => m.bulkJson !== undefined);
      return {
        revision: BigInt(s.revision),
        opLogCount: BigInt(s.opLogCount),
        zones: JSON.parse(s.zonesJson),
        items: JSON.parse(s.itemsJson),
        bulk: JSON.parse(s.bulkJson),
      };
    };
    const oWaitHostEvent = async predicate => {
      const deadline = Date.now() + 5000;
      for (;;) {
        oHost.send('org-drag-events');
        const res = await oHost.next(m => m.event === 'ORG-DRAG-EVENTS');
        const found = JSON.parse(res.eventsJson).find(predicate);
        if (found) return found;
        assert.ok(Date.now() < deadline, 'Part 2E timed out waiting for host drag event');
        await new Promise(r => setTimeout(r, 25));
      }
    };

    // 2E.0: Organizer grabs & previews shared-zone with 0 guests BEFORE Chrome connects.
    oHost.send('org-drag-begin-zone shared-zone');
    const oTok0 = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
    assert.match(oTok0, /^[1-9][0-9]*$/);
    oHost.send(`org-drag-preview ${oTok0} 180.5 140.25`);
    assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');

    const oTab = tabB;
    const omInfo = await cdp.eval(`(async () => {
      const c = await window.__dd.connectClient({
        spaceId: ${JSON.stringify(oSpaceId)},
        inviteId: ${JSON.stringify(oInviteId)},
        secretB64: ${JSON.stringify(oSecretB64)},
        displayName: 'ChromeOrgMember',
        pin: ${JSON.stringify(oPin)},
        remember: false,
        zoneDrag: true,
      });
      window.__om = c;
      return c.ready;
    })()`, oTab.sessionId);
    assert.equal(omInfo.role, 'member');
    assert.equal(omInfo.supportsZoneDrag, true);

    oHost.send('manual');
    await oHost.next(m => m.url && m.pin);
    const ovPromise = cdp.eval(`(async () => {
      const v = await window.__dd.connectClient({
        spaceId: ${JSON.stringify(oSpaceId)},
        inviteId: ${JSON.stringify(oInviteId)},
        secretB64: ${JSON.stringify(oSecretB64)},
        displayName: 'ChromeOrgViewer',
        pin: ${JSON.stringify(oPin)},
        remember: false,
        zoneDrag: true,
      });
      window.__ov = v;
      return v.ready;
    })()`, oTab.sessionId);
    oHost.send('approve-viewer');
    await oHost.next(m => m.url && m.pin);
    const ovInfo = await ovPromise;
    assert.equal(ovInfo.role, 'viewer');
    assert.equal(ovInfo.supportsZoneDrag, true);
    oHost.send('auto');
    await oHost.next(m => m.url && m.pin);

    await cdp.eval(`(async () => {
      for (let i = 0; i < 150; i++) {
        if (window.__om.zoneDragSubscribed() && window.__ov.zoneDragSubscribed() &&
            window.__om.cursors.isOpen() && window.__ov.cursors.isOpen()) return true;
        await new Promise(r => setTimeout(r, 20));
      }
      throw new Error('Part 2E Chrome drag channels not ready');
    })()`, oTab.sessionId);
    await new Promise(r => setTimeout(r, 100));

    // Active organizer drag survived first Chrome sync!
    oHost.send('org-active-drags');
    const oActive0 = JSON.parse((await oHost.next(m => m.event === 'ORG-ACTIVE-DRAGS')).dragsJson);
    assert.equal(oActive0.length, 1);
    assert.equal(oActive0[0].token, oTok0);
    // Chrome member cannot steal child of organizer-held zone.
    const oDenied = await cdp.eval(`(async () => {
      const m = window.__om;
      const from = m.dragEvents.length;
      const c = m.catalog().items.find(x => x.item_id === ${JSON.stringify(oChild1Id)});
      if (!m.beginDrag(c)) throw new Error('Chrome beginDrag returned false');
      return m.waitDragTarget('denied', 'card', ${JSON.stringify(oChild1Id)}, '0', 'shared-zone', from);
    })()`, oTab.sessionId);
    assert.equal(oDenied.token, '0');
    oHost.send(`org-drag-cancel ${oTok0}`);
    assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-CANCEL')).ok, 'true');
    assert.equal((await oInspect()).opLogCount, oOpLog);
    console.log('PASS Part 2E.1: 0-guest Swift organizer drag survived Chrome sync and blocked child grab');

    const oMarks = () => cdp.eval('({ m: window.__om.dragEvents.length, v: window.__ov.dragEvents.length })', oTab.sessionId);

    // 2E.2: Chrome holds zone -> Swift organizer denied -> preview visible on organizer -> Chrome cancels.
    {
      oHost.send('org-drag-clear');
      await oHost.next(m => m.event === 'ORG-DRAG-CLEARED');
      const idx = await oMarks();
      await cdp.eval(`window.__om.beginZoneDrag(window.__om.catalog().zones.find(x => x.zone_id === 'shared-zone'))`, oTab.sessionId);
      const granted = await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('granted', 'zone', 'shared-zone', null, undefined, ${idx.m}),
        window.__ov.waitDragTarget('granted', 'zone', 'shared-zone', null, undefined, ${idx.v}),
      ])`, oTab.sessionId);
      const cTok = granted[0].token;
      await oWaitHostEvent(e => e.status === 'granted' && e.token === cTok);
      oHost.send('org-drag-begin-zone shared-zone');
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).ok, 'false');
      assert.equal(await cdp.eval(`window.__om.previewDrag(${JSON.stringify(cTok)}, 160.25, 130.5)`, oTab.sessionId), true);
      const hp = await oWaitHostEvent(e => e.status === 'preview' && e.token === cTok);
      assert.deepEqual([hp.x, hp.y], [160.25, 130.5]);
      oHost.send(`org-display-item ${oChild1Id}`);
      const hChild = await oHost.next(m => m.event === 'ORG-DISPLAY-ITEM');
      assert.equal(Number(hChild.x), 160.25 + 20.5);
      assert.equal(Number(hChild.y), 130.5 + 30.25);
      const rIdx = await oMarks();
      assert.equal(await cdp.eval(`window.__om.cancelDrag(${JSON.stringify(cTok)})`, oTab.sessionId), true);
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('released', 'zone', 'shared-zone', ${JSON.stringify(cTok)}, undefined, ${rIdx.m}),
        window.__ov.waitDragTarget('released', 'zone', 'shared-zone', ${JSON.stringify(cTok)}, undefined, ${rIdx.v}),
      ])`, oTab.sessionId);
      await oWaitHostEvent(e => e.status === 'released' && e.token === cTok);
      assert.equal((await oInspect()).opLogCount, oOpLog);
      console.log('PASS Part 2E.2: Chrome zone drag denies Swift organizer and previews arrive on organizer');
    }

    // 2E.3: Swift organizer moves loose card & nested child -> Chrome member + viewer see previews & converge.
    {
      const idx = await oMarks();
      oHost.send(`org-drag-begin-item ${oLooseId}`);
      const lt = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('granted', 'card', ${JSON.stringify(oLooseId)}, ${JSON.stringify(lt)}, undefined, ${idx.m}),
        window.__ov.waitDragTarget('granted', 'card', ${JSON.stringify(oLooseId)}, ${JSON.stringify(lt)}, undefined, ${idx.v}),
      ])`, oTab.sessionId);
      const pIdx = await oMarks();
      oHost.send(`org-drag-preview ${lt} 512.5 412.25`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      const cp = await cdp.eval(`window.__ov.waitDragTarget('preview', 'card', ${JSON.stringify(oLooseId)}, ${JSON.stringify(lt)}, undefined, ${pIdx.v})`, oTab.sessionId);
      assert.deepEqual(cp.point, { x: 512.5, y: 412.25 });
      const rIdx = await oMarks();
      oHost.send(`org-drag-finish-item ${lt} ${oLooseId} 540.25 430.5`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'applied');
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('released', 'card', ${JSON.stringify(oLooseId)}, ${JSON.stringify(lt)}, undefined, ${rIdx.m}),
        window.__ov.waitDragTarget('released', 'card', ${JSON.stringify(oLooseId)}, ${JSON.stringify(lt)}, undefined, ${rIdx.v}),
      ])`, oTab.sessionId);
      oRev += 1n; oOpLog += 1n;
      await cdp.eval(`Promise.all([
        window.__om.waitRev(${JSON.stringify(String(oRev))}),
        window.__ov.waitRev(${JSON.stringify(String(oRev))}),
      ])`, oTab.sessionId);

      // Organizer nested child drag.
      const idx2 = await oMarks();
      oHost.send(`org-drag-begin-item ${oChild1Id}`);
      const ct = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('granted', 'card', ${JSON.stringify(oChild1Id)}, ${JSON.stringify(ct)}, 'shared-zone', ${idx2.m}),
        window.__ov.waitDragTarget('granted', 'card', ${JSON.stringify(oChild1Id)}, ${JSON.stringify(ct)}, 'shared-zone', ${idx2.v}),
      ])`, oTab.sessionId);
      oHost.send(`org-drag-finish-item ${ct} ${oChild1Id} 142.5 152.25`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'applied');
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('released', 'card', ${JSON.stringify(oChild1Id)}, ${JSON.stringify(ct)}, 'shared-zone', ${idx2.m}),
        window.__ov.waitDragTarget('released', 'card', ${JSON.stringify(oChild1Id)}, ${JSON.stringify(ct)}, 'shared-zone', ${idx2.v}),
      ])`, oTab.sessionId);
      oRev += 1n; oOpLog += 1n;
      await cdp.eval(`Promise.all([
        window.__om.waitRev(${JSON.stringify(String(oRev))}),
        window.__ov.waitRev(${JSON.stringify(String(oRev))}),
      ])`, oTab.sessionId);
      assert.equal((await oInspect()).opLogCount, oOpLog);
      console.log('PASS Part 2E.3: Swift organizer loose card and nested child drag converged on Chrome');
    }

    // 2E.4: Swift organizer 100-child bulk-zone drag -> 1 op, 1 zone_delta, 0 extra pages on both Chrome peers.
    {
      const bulk0 = await oInspect();
      const bZone0 = bulk0.zones.find(z => z.zone_id === 'bulk-zone');
      await new Promise(r => setTimeout(r, 130));
      const pre = await cdp.eval('({ m: window.__om.stats(), v: window.__ov.stats() })', oTab.sessionId);
      const idx = await oMarks();
      oHost.send('org-drag-begin-zone bulk-zone');
      const bt = (await oHost.next(m => m.event === 'ORG-DRAG-BEGIN')).token;
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('granted', 'zone', 'bulk-zone', ${JSON.stringify(bt)}, undefined, ${idx.m}),
        window.__ov.waitDragTarget('granted', 'zone', 'bulk-zone', ${JSON.stringify(bt)}, undefined, ${idx.v}),
      ])`, oTab.sessionId);
      const pIdx = await oMarks();
      oHost.send(`org-drag-preview ${bt} -35.25 735.5`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-PREVIEW')).ok, 'true');
      await cdp.eval(`window.__ov.waitDragTarget('preview', 'zone', 'bulk-zone', ${JSON.stringify(bt)}, undefined, ${pIdx.v})`, oTab.sessionId);
      const derived = await cdp.eval(`window.__ov.catalog().items
        .filter(i => i.zone_id === 'bulk-zone')
        .map(i => ({ item_id: i.item_id, pos: window.__ov.dragPosition(i.item_id) }))`, oTab.sessionId);
      assert.equal(derived.length, 100);
      for (const orig of bulk0.bulk) {
        const entry = derived.find(d => d.item_id === orig.item_id);
        assert.equal(entry.pos.x, -35.25 + (orig.x - bZone0.x));
        assert.equal(entry.pos.y, 735.5 + (orig.y - bZone0.y));
      }
      const rIdx = await oMarks();
      oHost.send(`org-drag-finish-zone ${bt} bulk-zone -35.25 735.5`);
      assert.equal((await oHost.next(m => m.event === 'ORG-DRAG-FINISH')).status, 'applied');
      await cdp.eval(`Promise.all([
        window.__om.waitDragTarget('released', 'zone', 'bulk-zone', ${JSON.stringify(bt)}, undefined, ${rIdx.m}),
        window.__ov.waitDragTarget('released', 'zone', 'bulk-zone', ${JSON.stringify(bt)}, undefined, ${rIdx.v}),
      ])`, oTab.sessionId);
      oRev += 1n; oOpLog += 1n;
      await cdp.eval(`Promise.all([
        window.__om.waitRev(${JSON.stringify(String(oRev))}),
        window.__ov.waitRev(${JSON.stringify(String(oRev))}),
      ])`, oTab.sessionId);
      await new Promise(r => setTimeout(r, 130));
      const post = await cdp.eval('({ m: window.__om.stats(), v: window.__ov.stats() })', oTab.sessionId);
      for (const [label, preS, postS] of [['ChromeOrgMember', pre.m, post.m], ['ChromeOrgViewer', pre.v, post.v]]) {
        assert.equal(postS.zoneDeltas - preS.zoneDeltas, 1, `${label}: expected 1 zone_delta`);
        assert.equal(postS.syncRequests - preS.syncRequests, 0, `${label}: expected 0 sync requests`);
        assert.equal(postS.snapshotPages - preS.snapshotPages, 0, `${label}: expected 0 snapshot pages`);
      }
      const bulkAfter = await oInspect();
      assert.equal(bulkAfter.opLogCount, oOpLog);
      console.log('PASS Part 2E.4: 100-child bulk-zone Swift organizer -> Chrome: zero-drift preview, 1 op, 1 zone_delta, 0 extra pages');
    }

    await cdp.eval('window.__om.close(); window.__ov.close(); true', oTab.sessionId);
    await assertCleanTab(oTab.sessionId, 'Part 2E');
    assert.deepEqual(cdp.cspViolations, [], `Part 2E CSP violations: ${JSON.stringify(cdp.cspViolations)}`);
    assert.deepEqual(cdp.exceptions, [], `Part 2E uncaught exceptions: ${JSON.stringify(cdp.exceptions)}`);
    await cdp.send('Target.closeTarget', { targetId: oTab.targetId });
    await oHost.stop();
    console.log('PASS Part 2E: zero CSP violations and zero uncaught exceptions');
  }

  // =========================================================================
  // Part 2F: Real Chrome (unmodified space-app.js) ↔ Swift live file status
  // =========================================================================
  {
    phaseTimer.refresh();
    const fsTempDir = mkdtempSync(join(tmpdir(), 'dd-s42b-browser-rtc-'));
    const fsChildren = [];
    const spawnFs = (bin, args) => {
      const p = spawn(bin, args, { stdio: ['pipe', 'pipe', 'inherit'] });
      fsChildren.push(p);
      children.push(p);
      return p;
    };
    try {
      const sha256Hex = buf => createHash('sha256').update(buf).digest('hex');
      const orgContent = Buffer.from('chrome-interop-org-file-v1');
      const orgMutated = Buffer.from('chrome-interop-org-MUTATED!');
      const g1Content = Buffer.from('chrome-interop-guest-file-1');
      const g1Mutated = Buffer.from('chrome-interop-guest-MUTATE');
      const g2Content = Buffer.from('chrome-interop-guest-file-2');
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
      const orgMtime = Math.trunc(statSync(orgPath).mtimeMs);
      const g1Mtime = Math.trunc(statSync(g1Path).mtimeMs);
      const g2Mtime = Math.trunc(statSync(g2Path).mtimeMs);

      const ownerIdent = JSON.parse(execFileSync(process.argv[3], ['--gen-identity'], { encoding: 'utf8' }).trim());
      const fsHost = makeJsonClient(spawnFs(process.argv[2], [String(port)]), 'fs-browser-host');
      fsHost.send('seed-file-status ' + JSON.stringify({
        ownerDeviceId: ownerIdent.deviceId,
        ownerPublicKeyB64: ownerIdent.publicKeyB64,
        orgFilePath: orgPath,
        orgFileSha256: sha256Hex(orgContent),
        orgFileSize: orgContent.length,
        orgFileMtimeMs: orgMtime,
        guestFile1Path: null,
        guestFile1Sha256: sha256Hex(g1Content),
        guestFile1Size: g1Content.length,
        guestFile2Sha256: sha256Hex(g2Content),
        guestFile2Size: g2Content.length,
      }));
      const fsSeed = await fsHost.next(m => m.event === 'FILE-STATUS-SEEDED');

      const joinWithSpaceApp = async (label) => {
        const tab = await openTab(fsSeed.url);
        await cdp.eval(`(async () => {
          window.__ddFileStatusEvents = [];
          const waitFor = (fn, ms = 12000) => new Promise((resolve, reject) => {
            const start = performance.now();
            const tick = () => {
              if (fn()) return resolve();
              if (performance.now() - start > ms) return reject(new Error('UI waitFor timeout'));
              setTimeout(tick, 30);
            };
            tick();
          });
          await waitFor(() => !document.getElementById('space-join-card').hidden);
          const card = document.getElementById('space-catalog-card');
          card.addEventListener('space-file-status', ev => {
            window.__ddFileStatusEvents.push(ev.detail);
          });
          document.getElementById('guest-name-input').value = ${JSON.stringify(label)};
          document.getElementById('guest-pin-input').value = ${JSON.stringify(fsSeed.pin)};
          document.getElementById('space-join-btn').click();
          await waitFor(() => !card.hidden && card.isFileStatusSubscribed());
          return true;
        })()`, tab.sessionId);
        return tab;
      };

      const waitChromeStatus = async (tab, itemId, availability, state, reason) => {
        const res = await cdp.eval(`(async () => {
          const card = document.getElementById('space-catalog-card');
          const deadline = performance.now() + 10000;
          while (performance.now() < deadline) {
            const st = card.getLiveFileStatus(${JSON.stringify(itemId)});
            if (st && st.effectiveAvailability === ${JSON.stringify(availability)} &&
                st.verificationState === ${JSON.stringify(state)} &&
                st.reason === ${JSON.stringify(reason)}) {
              return st;
            }
            await new Promise(r => setTimeout(r, 25));
          }
          return card.getLiveFileStatus(${JSON.stringify(itemId)});
        })()`, tab.sessionId);
        assert.ok(res, `Chrome missing status for ${itemId}`);
        assert.equal(res.effectiveAvailability, availability, `${itemId} availability`);
        assert.equal(res.verificationState, state, `${itemId} state`);
        assert.equal(res.reason, reason, `${itemId} reason`);
        assert.equal(res.canStartTransfer, false, `${itemId} canStartTransfer must stay false`);
        return res;
      };

      // S4.3d: use the shipped card API in the actual page, never a second RTC client.
      // Keep the grants, signatures and peer keys inside the application.
      const callTransfer = (tab, method, arg) => cdp.eval(
        `document.getElementById('space-catalog-card').${method}(${JSON.stringify(arg)})`, tab.sessionId);
      const waitBrowserLinks = async (tab, ...ids) => {
        const expected = ids.sort();
        const state = await cdp.eval(`(async () => {
          const card = document.getElementById('space-catalog-card');
          const deadline = performance.now() + 12000;
          const expected = ${JSON.stringify(expected)};
          for (;;) {
            const ready = [...card.readyTransferIds()].sort();
            const grants = card.activeTransferGrants().length;
            if (performance.now() >= deadline ||
                (grants === expected.length && JSON.stringify(ready) === JSON.stringify(expected))) {
              return { ready, grants };
            }
            await new Promise(resolve => setTimeout(resolve, 25));
          }
        })()`, tab.sessionId);
        assert.deepEqual(state, { ready: expected, grants: expected.length }, 'Chrome direct links and active grants');
      };
      const checkSwiftLinks = async (client, grants, ready) => {
        client.send('active-transfers');
        const state = await client.next(m => m.event === 'TRANSFER-LIST');
        assert.equal(state.ids, grants.sort().join(','), 'Swift active grants');
        assert.equal(state.readyIds, ready.sort().join(','), 'Swift direct connections');
      };
      const openBrowserLink = async (tab, itemId, owner, coordinated = []) => {
        const id = await callTransfer(tab, 'requestTransfer', itemId);
        assert.ok(typeof id === 'string' && id.length > 0, `Chrome must request ${itemId}`);
        assert.equal(await callTransfer(tab, 'requestTransfer', itemId), id, 'duplicate request reuses transfer ID');
        const [event] = await Promise.all([
          owner.next(m => m.transferId === id && ['DIRECT-READY', 'TRANSFER-END'].includes(m.event)),
          waitBrowserLinks(tab, id),
        ]);
        assert.equal(event.event, 'DIRECT-READY', `Swift did not authenticate ${itemId}: ${event.reason}`);
        await checkSwiftLinks(owner, [...coordinated, id], [id]);
        return id;
      };

      // 2F.1: Chrome Observer 1 (unmodified space-app.js) + legacy v1 Swift guest.
      const obs1Tab = await joinWithSpaceApp('ChromeFSObs1');
      const legSwift = makeJsonClient(spawnFs(process.argv[3], ['--two-writer']), 'FS-Browser-Legacy');
      legSwift.send(JSON.stringify({ url: fsSeed.url, pin: fsSeed.pin, name: 'FS-Browser-Legacy', legacyCatalogV1: true }));
      const legReady = await legSwift.next(m => m.event === 'READY');
      assert.equal(legReady.supportsFileStatus, false);
      assert.equal(legReady.fileAvailabilities['org-file-1'], 'offline');
      assert.equal(legReady.fileAvailabilities['guest-file-1'], 'offline');

      const orgOk = await waitChromeStatus(obs1Tab, 'org-file-1', 'available', 'verified', 'available');
      assert.equal(orgOk.isOriginalVerified, true);
      await waitChromeStatus(obs1Tab, 'guest-file-1', 'owner_offline', 'not_applicable', 'owner_offline');
      await waitChromeStatus(obs1Tab, 'guest-file-2', 'owner_offline', 'not_applicable', 'owner_offline');
      assert.equal(await callTransfer(obs1Tab, 'requestTransfer', 'guest-file-1'), null, 'no request for offline owner');
      console.log('PASS Part 2F.1: unmodified space-app.js sees organizer verified & guest offline; legacy v1 sees offline');

      // 2F.2: Swift owner-guest connects via trusted resume & verifies both files live.
      const makeBindings = (p1, m1, p2, m2) => [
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
        const client = makeJsonClient(spawnFs(process.argv[3], ['--two-writer']), label);
        client.send(JSON.stringify({
          name: label,
          resumeOrigin: `http://127.0.0.1:${port}`,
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
      const owner1 = await startOwner('FS-Browser-Owner1', makeBindings(g1Path, g1Mtime, g2Path, g2Mtime));
      await waitChromeStatus(obs1Tab, 'guest-file-1', 'available', 'verified', 'available');
      await waitChromeStatus(obs1Tab, 'guest-file-2', 'available', 'verified', 'available');
      console.log('PASS Part 2F.2: unmodified space-app.js sees Swift owner-guest files verified live');

      // 2F.3: Late-joining Chrome Observer 2 immediately receives full verified snapshot.
      const obs2Tab = await joinWithSpaceApp('ChromeFSObs2');
      await waitChromeStatus(obs2Tab, 'org-file-1', 'available', 'verified', 'available');
      await waitChromeStatus(obs2Tab, 'guest-file-1', 'available', 'verified', 'available');
      await waitChromeStatus(obs2Tab, 'guest-file-2', 'available', 'verified', 'available');
      console.log('PASS Part 2F.3: late-joining space-app.js receives full current verified snapshot');

      const received = await cdp.eval(`(async () => {
        const card = document.getElementById('space-catalog-card');
        const id = await card.downloadFile('guest-file-1');
        if (!id) return null;
        const deadline = performance.now() + 12000;
        while (performance.now() < deadline) {
          const blob = card.downloadResult(id);
          if (blob) {
            const bytes = Array.from(new Uint8Array(await blob.arrayBuffer()));
            card.forgetDownload(id);
            return bytes;
          }
          await new Promise(resolve => setTimeout(resolve, 25));
        }
        return null;
      })()`, obs1Tab.sessionId);
      assert.deepEqual(received, Array.from(g1Content), 'Chrome receives verified Swift original');
      await waitBrowserLinks(obs1Tab);
      console.log('PASS Part 2F file: Chrome receives verified Swift guest file');

      // Open one direct guest pair, cancel it, then leave two independent pairs open.
      fsHost.send('short-lease');
      await fsHost.next(m => m.event === 'SHORT-LEASE');
      const cancelled = await openBrowserLink(obs1Tab, 'guest-file-1', owner1);
      const renewed = await owner1.next(m => m.transferId === cancelled &&
        ['DIRECT-READY', 'TRANSFER-END'].includes(m.event));
      assert.equal(renewed.event, 'DIRECT-READY', 'renewed grant authenticates again');
      await waitBrowserLinks(obs1Tab, cancelled);
      console.log('PASS Part 2F renewal: Chrome retains transfer ID across reauthentication');
      await checkSwiftLinks(fsHost, [cancelled], []);
      await waitBrowserLinks(obs2Tab);
      await callTransfer(obs1Tab, 'cancelTransfer', cancelled);
      await owner1.next(m => m.event === 'TRANSFER-END' && m.transferId === cancelled);
      await waitBrowserLinks(obs1Tab);
      await checkSwiftLinks(owner1, [], []);
      await checkSwiftLinks(fsHost, [], []);
      const guestLink = await openBrowserLink(obs1Tab, 'guest-file-1', owner1);
      assert.notEqual(guestLink, cancelled, 'a cancelled grant must not be reused');
      const orgLink = await openBrowserLink(obs2Tab, 'org-file-1', fsHost, [guestLink]);
      await checkSwiftLinks(fsHost, [guestLink, orgLink], [orgLink]);
      await waitBrowserLinks(obs1Tab, guestLink);
      console.log('PASS Part 2F.3a: Chrome ↔ Swift guest and organizer direct links, independent grants, duplicate and cancel');

      // 2F.4: Disconnect owner -> both Chrome observers see owner_offline; org-file-1 stays verified.
      await owner1.stop();
      await Promise.all([obs1Tab, obs2Tab].flatMap(t => [
        waitChromeStatus(t, 'guest-file-1', 'owner_offline', 'not_applicable', 'owner_offline'),
        waitChromeStatus(t, 'guest-file-2', 'owner_offline', 'not_applicable', 'owner_offline'),
        waitChromeStatus(t, 'org-file-1', 'available', 'verified', 'available'),
      ]));
      await waitBrowserLinks(obs1Tab);
      await waitBrowserLinks(obs2Tab, orgLink);
      await checkSwiftLinks(fsHost, [orgLink], [orgLink]);
      console.log('PASS Part 2F.4: owner disconnect marks guest files owner_offline in Chrome');

      // 2F.5: Mutate org-file-1 and guest-file-1, remove guest-file-2 -> version_changed & file_moved.
      writeFileSync(orgPath, orgMutated);
      utimesSync(orgPath, fixedTime, fixedTime);
      fsHost.send('reverify-org-file');
      await fsHost.next(m => m.event === 'ORG-FILE-REVERIFIED');
      writeFileSync(g1Path, g1Mutated);
      utimesSync(g1Path, fixedTime, fixedTime);
      writeFileSync(g2MovedPath, g2Content);
      utimesSync(g2MovedPath, fixedTime, fixedTime);
      unlinkSync(g2Path);
      const owner2 = await startOwner('FS-Browser-Owner2', makeBindings(g1Path, g1Mtime, g2Path, g2Mtime));
      await Promise.all([obs1Tab, obs2Tab].flatMap(t => [
        waitChromeStatus(t, 'org-file-1', 'version_changed', 'failed', 'verification_failed'),
        waitChromeStatus(t, 'guest-file-1', 'version_changed', 'failed', 'verification_failed'),
        waitChromeStatus(t, 'guest-file-2', 'file_moved', 'failed', 'verification_failed'),
      ]));
      await fsHost.next(m => m.event === 'TRANSFER-END' && m.transferId === orgLink);
      await waitBrowserLinks(obs2Tab);
      await checkSwiftLinks(fsHost, [], []);
      assert.equal(await callTransfer(obs2Tab, 'requestTransfer', 'org-file-1'), null, 'invalidated original remains blocked');
      console.log('PASS Part 2F.5a: lost owner closes only its link, organizer recheck retires changed file');
      console.log('PASS Part 2F.5: mutated/missing organizer and guest files detected in Chrome');

      // 2F.6: Restore & relink -> all three recover to available/verified.
      writeFileSync(orgPath, orgContent);
      utimesSync(orgPath, fixedTime, fixedTime);
      fsHost.send('reverify-org-file');
      await fsHost.next(m => m.event === 'ORG-FILE-REVERIFIED');
      writeFileSync(g1Path, g1Content);
      utimesSync(g1Path, fixedTime, fixedTime);
      owner2.send('reverify guest-file-1');
      await owner2.next(m => m.event === 'REVERIFY-SENT');
      owner2.send(`relink guest-file-2 ${g2MovedPath} loopback-g-vol LoopbackGuest v1-g2`);
      await owner2.next(m => m.event === 'RELINK-SENT');
      await Promise.all([obs1Tab, obs2Tab].flatMap(t => [
        waitChromeStatus(t, 'org-file-1', 'available', 'verified', 'available'),
        waitChromeStatus(t, 'guest-file-1', 'available', 'verified', 'available'),
        waitChromeStatus(t, 'guest-file-2', 'available', 'verified', 'available'),
      ]));
      console.log('PASS Part 2F.6: restore and relink recover all files in Chrome');

      const restoredLink = await openBrowserLink(obs1Tab, 'guest-file-1', owner2);
      assert.notEqual(restoredLink, guestLink);
      await checkSwiftLinks(fsHost, [restoredLink], []);

      // 2F.7: Revoke owner -> owner files become unpublished/item_deleted in Chrome.
      fsHost.send(`revoke-device ${ownerIdent.deviceId}`);
      await fsHost.next(m => m.revoked === 'true');
      await owner2.next(m => m.event === 'ENDED');
      await owner2.stop();
      await Promise.all([obs1Tab, obs2Tab].flatMap(t => [
        waitChromeStatus(t, 'guest-file-1', 'unpublished', 'not_applicable', 'item_deleted'),
        waitChromeStatus(t, 'guest-file-2', 'unpublished', 'not_applicable', 'item_deleted'),
        waitChromeStatus(t, 'org-file-1', 'available', 'verified', 'available'),
      ]));

      await waitBrowserLinks(obs1Tab);
      await checkSwiftLinks(fsHost, [], []);
      assert.equal(await callTransfer(obs1Tab, 'requestTransfer', 'guest-file-1'), null, 'revoked publication is blocked');
      console.log('PASS Part 2F.7: new grant after reconnect, owner revocation closes direct link and clears grant');

      // 2F.8: Revoke Chrome Observer 2 -> session ends and statuses are cleared.
      fsHost.send('list-members');
      const membersReply = await fsHost.next(m => m.event === 'MEMBERS-LIST');
      const membersList = JSON.parse(membersReply.membersJson);
      const obs2Member = membersList.find(m => m.displayName === 'ChromeFSObs2');
      assert.ok(obs2Member, 'ChromeFSObs2 member not found for revocation');
      fsHost.send(`revoke-device ${obs2Member.deviceId}`);
      await fsHost.next(m => m.revoked === 'true');
      const obs2Cleared = await cdp.eval(`(async () => {
        const card = document.getElementById('space-catalog-card');
        const deadline = performance.now() + 8000;
        while (performance.now() < deadline) {
          if (!card.isFileStatusSubscribed() && Object.keys(card.getAllLiveFileStatuses()).length === 0) {
            return {
              errorVisible: !document.getElementById('space-error-card').hidden,
              events: window.__ddFileStatusEvents,
            };
          }
          await new Promise(r => setTimeout(r, 25));
        }
        return null;
      })()`, obs2Tab.sessionId);
      assert.ok(obs2Cleared, 'ChromeFSObs2 did not clear statuses on revoke');
      assert.equal(obs2Cleared.errorVisible, true);
      assert.equal(obs2Cleared.events.at(-1)?.type, 'cleared');

      // 2F.9: Verify zero leaked private fields in Chrome events and zero file-status frames on legacy v1.
      const forbiddenKeys = [
        'local_path', 'volume_identifier', 'volume_name', 'bookmark_b64',
        'binding_fingerprint', 'owner_device_id', 'role', 'display_name',
        'check_session_id', 'check_sequence', 'checked_at_ms', 'can_request_download',
        'secrets', 'pin',
      ];
      for (const tab of [obs1Tab, obs2Tab]) {
        const evs = await cdp.eval('window.__ddFileStatusEvents', tab.sessionId);
        const serialized = JSON.stringify(evs);
        for (const k of forbiddenKeys) {
          assert.ok(!serialized.includes(`"${k}"`), `Chrome received forbidden key ${k}`);
        }
        assert.ok(evs.length > 0);
      }
      legSwift.send('stats');
      const legStats = await legSwift.next(m => m.event === 'STATS');
      assert.equal(legStats.transferFrames, 0, 'legacy v1 guest received direct transfer frames');
      assert.equal(legStats.fileStatusFrames, 0, 'legacy v1 guest received SPACE_FILE_STATUS_* frames');

      await assertCleanTab(obs1Tab.sessionId, 'Part 2F Obs1');
      await assertCleanTab(obs2Tab.sessionId, 'Part 2F Obs2');
      assert.deepEqual(cdp.cspViolations, [], `Part 2F CSP violations: ${JSON.stringify(cdp.cspViolations)}`);
      assert.deepEqual(cdp.exceptions, [], `Part 2F uncaught exceptions: ${JSON.stringify(cdp.exceptions)}`);
      await cdp.send('Target.closeTarget', { targetId: obs1Tab.targetId });
      await cdp.send('Target.closeTarget', { targetId: obs2Tab.targetId });
      await legSwift.stop();
      await fsHost.stop();
      console.log('PASS Part 2F: Chrome space-app.js live file status interop, revoke, zero leaks, zero CSP violations');
    } finally {
      for (const p of fsChildren) if (p.exitCode === null && !p.signalCode) p.kill();
      rmSync(fsTempDir, { recursive: true, force: true });
    }
  }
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
