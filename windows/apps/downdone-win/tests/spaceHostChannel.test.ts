import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { hostCatalogChannels } from '../src/p2p/spaceHostChannel.ts';
import { catalogReader, type GuestChannelEvent } from '../src/p2p/spaceGuestChannel.ts';
import type { DragTarget } from '../../../../Server/signaling/public/assets/space-drag.js';

const tick = () => new Promise(resolve => setImmediate(resolve));
const encode = msg => new TextEncoder().encode(JSON.stringify(msg)).buffer;
const request = { type: 'SPACE_SYNC_REQUEST' };

function setup(t, page, move, onCatalogChanged, spaceId = 'space-test', cursorPolicy = undefined) {
  const sent = [], ice = [], offers = [];
  const dc = {
    readyState: 'open', bufferedAmount: 0,
    send(data) { sent.push(data); },
    close() { this.readyState = 'closed'; },
  };
  const pc = {
    sctp: { maxMessageSize: 16384 },
    createDataChannel(label, opts) {
      assert.equal(label, 'downdone-space-v1');
      assert.equal(opts.ordered, true);
      return dc;
    },
    async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
    async setLocalDescription(desc) { this.localDescription = desc; },
    async setRemoteDescription(desc) { this.remoteDescription = desc; },
    async addIceCandidate(c) { assert.ok(this.remoteDescription); ice.push(c.candidate); },
    close() { this.closed = true; },
  };
  const channels = hostCatalogChannels(spaceId, {
    offer: (peer, sdp) => offers.push([peer, sdp]), sendIce: () => {},
  }, page, cfg => { assert.deepEqual(cfg.iceServers, []); return pc; }, move, onCatalogChanged, undefined, undefined, cursorPolicy);
  t.after(channels.close);
  const event = (type, data) => channels.handle({ type, peerId: 'guest', ...data });
  event('ready', { iceServers: [] });
  event('admitted', { publicKeyB64: 'pinned-key' });
  const open = async () => {
    event('ice', { candidate: { candidate: 'candidate:1 typ host' } });
    event('ice', { candidate: { candidate: 'candidate:2 typ relay' } });
    event('answer', { sdp: 'answer' });
    await tick();
    assert.deepEqual(offers, [['guest', 'v=0']]);
    assert.deepEqual(ice, ['candidate:1 typ host']);
    dc.onopen();
  };
  return { pc, dc, event, open, sent, channels };
}

test('legacy catalog → guest reader: fetch every page against native identity and negotiated size', async t => {
  const calls = [];
  const { dc, sent, open } = setup(t, async params => {
    calls.push(params);
    return JSON.stringify({
      type: 'SPACE_CATALOG_SNAPSHOT', revision: '27', offset: params.offset,
      space: { title: 'Съёмка', preferred_view: 'list' },
      items: [{ item_id: String(params.offset) }],
      next: params.offset === 0 ? 7 : undefined,
    });
  });
  await open();
  const results = [];
  let delivery;
  const reader = catalogReader(bytes => {
    // Emulate a v1 guest, which never advertises support for zones.
    const { catalog_version, ...legacy } = decode(bytes);
    delivery = dc.onmessage({ data: encode(legacy) });
  }, page => results.push(page));
  reader.refresh();
  await delivery;
  reader.read(sent[0].buffer);
  assert.equal(results.length, 0);
  await delivery;
  reader.read(sent[1].buffer);
  assert.deepEqual(results[0].items, [{ item_id: '0' }, { item_id: '7' }]);
  const base = { spaceId: 'space-test', peerId: 'guest', peerKey: 'pinned-key', maxBytes: 16384 };
  assert.deepEqual(calls, [{ ...base, revision: null, offset: 0 }, { ...base, revision: '27', offset: 7 }]);
});

const { pages } = JSON.parse(readFileSync(new URL('../../../../fixtures/stage7/catalog-zones-v2.json', import.meta.url)));

test('v2 reader negotiates every page, preserves UInt64 and delivers zones atomically', async t => {
  const calls = [];
  const { dc, sent, open } = setup(t, async params => {
    calls.push(params);
    return JSON.stringify(pages[params.offset]);
  }, undefined, undefined, 'space-network');
  await open();
  const results = [];
  let delivery;
  const reader = catalogReader(bytes => { delivery = dc.onmessage({ data: bytes.buffer }); },
    catalog => results.push(catalog), undefined, 'space-network');
  reader.refresh();
  for (const [offset, expected] of pages.entries()) {
    await delivery;
    assert.deepEqual(calls[offset], {
      spaceId: 'space-network', peerId: 'guest', peerKey: 'pinned-key', maxBytes: 16384,
      catalogVersion: 2, accessGeneration: offset ? '7' : undefined,
      revision: offset ? '9007199254740993' : null, offset,
    });
    assert.equal(results.length, 0);
    assert.deepEqual(decode(sent[offset]), expected);
    reader.read(sent[offset].buffer);
  }
  assert.equal(results.length, 1);
  assert.deepEqual(results[0].zones, pages.flatMap(p => p.zones));
  assert.deepEqual(results[0].items, pages.flatMap(p => p.items));
});

test('v2 host rejects skipped pages, stale generation and downgrade before native lookup', async t => {
  const cursor = { ...request, catalog_version: 2, offset: 1, revision: pages[0].revision, access_generation: '7' };
  for (const change of [{ offset: 2 }, { access_generation: '6' }, { revision: '0' }, { catalog_version: 1 },
                        { access_generation: undefined }, { revision: 9007199254740992 }]) {
    let calls = 0;
    const { dc, sent, open } = setup(t, async () => { calls++; return JSON.stringify(pages[0]); },
      undefined, undefined, 'space-network');
    await open();
    await dc.onmessage({ data: encode({ ...request, catalog_version: 2 }) });
    await dc.onmessage({ data: encode({ ...cursor, ...change }) });
    assert.equal(calls, 1);
    assert.equal(sent.length, 1);
    assert.equal(dc.readyState, 'closed');
  }
});

test('no pre-answer reads, no malformed offsets, no unbounded frames or TURN', async t => {
  for (const data of [null, '{}', new ArrayBuffer(4097), encode({ ...request, offset: 2 }),
    encode({ ...request, revision: '1', offset: -1 }), encode({ ...request, revision: '1', offset: 20001 })]) {
    let reads = 0;
    const { pc, dc, sent, open } = setup(t, async () => { reads++; return '{}'; });
    if (data !== null) await open();
    await dc.onmessage({ data: data ?? encode(request) });
    assert.ok(pc.closed);
    assert.equal(reads, 0);
    assert.equal(sent.length, 0);
  }
  const channels = hostCatalogChannels('space-test', {}, () => {});
  assert.throws(() => channels.handle({ type: 'ready', iceServers: [{ urls: 'turn:relay.invalid' }] }));
});

test('revocation while native read is in flight suppresses delivery and closes the channel', async t => {
  const { promise, resolve } = Promise.withResolvers();
  const { pc, dc, sent, open, event } = setup(t, () => promise);
  await open();
  const pending = dc.onmessage({ data: encode(request) });
  await tick();
  event('left');
  resolve('{}');
  await pending;
  assert.equal(sent.length, 0);
  assert.ok(pc.closed);
  assert.equal(dc.readyState, 'closed');
});

test('native policy rejection or oversized response terminates only that connection', async t => {
  for (const read of [async () => { throw new Error('revoked'); }, async () => 'x'.repeat(16385)]) {
    const { pc, dc, sent, open } = setup(t, read);
    await open();
    await dc.onmessage({ data: encode(request) });
    assert.ok(pc.closed);
    assert.equal(sent.length, 0);
  }
});

const decode = bytes => JSON.parse(new TextDecoder().decode(bytes));
const operation = '{"op_id":"op-a","base_item_revision":9007199254740993}';
const moveFrame = encode({ type: 'SPACE_MOVE', operation, peerId: 'fake', peerKey: 'fake' });
const result = { type: 'SPACE_MOVE_RESULT', id: 'op-a' };
const change = { type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' };
const page = async () => JSON.stringify({ type: 'SPACE_CATALOG_SNAPSHOT', revision: '9007199254740993' });

test('pinned identity and exact JSON reach native policy, only applied moves invalidate the catalog', async t => {
  for (const status of ['denied', 'conflict', 'duplicate', 'applied']) {
    const calls = [];
    const { dc, open, sent } = setup(t, page, async params => {
      calls.push(params);
      return JSON.stringify({ ...result, status, ...(status === 'applied' && { revision: change.revision }) });
    });
    await open();
    await dc.onmessage({ data: encode(request) });
    await dc.onmessage({ data: moveFrame });
    assert.deepEqual(calls, [{ spaceId: 'space-test', peerId: 'guest', peerKey: 'pinned-key', operationJson: operation }]);
    assert.deepEqual(sent.slice(1).map(decode), [{ ...result, status }, ...(status === 'applied' ? [change] : [])]);
    assert.equal(dc.readyState, 'open');
  }
});

test('invalid move frame or invalid applied revision fails closed', async t => {
  for (const [data, openFirst, count] of [
    [moveFrame, false, 0], [encode({ type: 'SPACE_MOVE', operation: {} }), true, 0],
    [moveFrame, true, 1],
  ]) {
    let calls = 0;
    const { dc, open, sent } = setup(t, page, async () => {
      calls++;
      return JSON.stringify({ ...result, status: 'applied', revision: '18446744073709551616' });
    });
    if (openFirst) await open();
    await dc.onmessage({ data });
    assert.equal(calls, count);
    assert.equal(sent.length, 0);
    assert.equal(dc.readyState, 'closed');
  }
});

test('confirmed move from a departing peer reaches only subscribed readers including a concurrent first page', async t => {
  const peers = new Map();
  const pending = Promise.withResolvers();
  const moving = Promise.withResolvers();
  let created;
  const channels = hostCatalogChannels('space-test', { offer() {} },
    params => params.peerId === 'loading' ? pending.promise : page(), () => ({
      createDataChannel() {
        const dc = {
          readyState: 'open', bufferedAmount: 0, sent: [],
          send(bytes) { this.sent.push(decode(bytes)); },
          close() { this.readyState = 'closed'; },
        };
        peers.set(created, dc);
        return dc;
      },
      async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
      async setLocalDescription(d) { this.localDescription = d; },
      async setRemoteDescription() {}, close() {},
    }), () => moving.promise);
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (const peerId of ['writer', 'reader', 'loading', 'idle']) {
    created = peerId;
    channels.handle({ type: 'admitted', peerId, publicKeyB64: peerId });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
  }
  await tick();
  for (const peer of peers.values()) peer.onopen();
  const read = id => peers.get(id).onmessage({ data: encode(request) });
  await read('reader');
  const loading = read('loading');
  const writer = peers.get('writer');
  const write = writer.onmessage({ data: moveFrame });
  const queued = read('writer');
  await tick();
  channels.remove('writer');
  moving.resolve(JSON.stringify({ ...result, status: 'applied', revision: change.revision }));
  await Promise.all([write, queued]);
  assert.deepEqual(writer.sent, []);
  assert.deepEqual(peers.get('idle').sent, []);
  assert.deepEqual(peers.get('reader').sent.slice(1), [change]);
  assert.deepEqual(peers.get('loading').sent, []);
  pending.resolve(await page());
  await loading;
  assert.deepEqual(peers.get('loading').sent.slice(1), [change]);
});

test('onCatalogChanged fires only on confirmed applied moves with valid revision and stops after close()', async t => {
  for (const status of ['denied', 'conflict', 'duplicate']) {
    const revisions = [];
    const { dc, open } = setup(
      t,
      page,
      async () => JSON.stringify({ ...result, status, revision: change.revision }),
      rev => revisions.push(rev),
    );
    await open();
    await dc.onmessage({ data: moveFrame });
    assert.deepEqual(revisions, []);
  }

  const invalidRevisions = [];
  const invalidSetup = setup(
    t,
    page,
    async () => JSON.stringify({ ...result, status: 'applied', revision: '18446744073709551616' }),
    rev => invalidRevisions.push(rev),
  );
  await invalidSetup.open();
  await invalidSetup.dc.onmessage({ data: moveFrame });
  assert.deepEqual(invalidRevisions, []);

  const appliedRevisions = [];
  const okSetup = setup(
    t,
    page,
    async () => JSON.stringify({ ...result, status: 'applied', revision: change.revision }),
    rev => appliedRevisions.push(rev),
  );
  await okSetup.open();
  await okSetup.dc.onmessage({ data: moveFrame });
  assert.deepEqual(appliedRevisions, [change.revision]);

  // Same revision must not re-fire
  await okSetup.dc.onmessage({ data: moveFrame });
  assert.deepEqual(appliedRevisions, [change.revision]);

  // Closing channels suppresses late callback after an in-flight move resolves
  const moving = Promise.withResolvers();
  const closedRevisions = [];
  const closingSetup = setup(t, page, () => moving.promise, rev => closedRevisions.push(rev));
  await closingSetup.open();
  const inFlight = closingSetup.dc.onmessage({ data: moveFrame });
  await tick();
  closingSetup.channels.close();
  moving.resolve(JSON.stringify({ ...result, status: 'applied', revision: '9007199254740995' }));
  await inFlight;
  assert.deepEqual(closedRevisions, []);

  // Departing writer mid-commit still notifies organizer and remaining readers while host stays open
  const peers = new Map();
  const writerMoving = Promise.withResolvers();
  const hostRevisions = [];
  let created;
  const channels = hostCatalogChannels(
    'space-test',
    { offer() {}, sendIce() {} },
    page,
    () => ({
      createDataChannel() {
        const dc = {
          readyState: 'open',
          bufferedAmount: 0,
          sent: [],
          send(bytes) { this.sent.push(decode(bytes)); },
          close() { this.readyState = 'closed'; },
        };
        peers.set(created, dc);
        return dc;
      },
      async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
      async setLocalDescription(d) { this.localDescription = d; },
      async setRemoteDescription() {},
      close() {},
    }),
    () => writerMoving.promise,
    rev => hostRevisions.push(rev),
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (const peerId of ['writer', 'reader']) {
    created = peerId;
    channels.handle({ type: 'admitted', peerId, publicKeyB64: peerId });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
  }
  await tick();
  for (const peer of peers.values()) peer.onopen();
  await peers.get('reader').onmessage({ data: encode(request) });
  const write = peers.get('writer').onmessage({ data: moveFrame });
  await tick();
  channels.remove('writer');
  writerMoving.resolve(JSON.stringify({ ...result, status: 'applied', revision: change.revision }));
  await write;
  assert.deepEqual(hostRevisions, [change.revision]);
  assert.deepEqual(peers.get('reader').sent.slice(1), [change]);
});

test('notifyCatalogChanged fans out revisions only to subscribed readers without firing onCatalogChanged', async t => {
  const peers = new Map();
  const pendingFirstPage = Promise.withResolvers();
  const hostCallbacks = [];
  let created;
  const channels = hostCatalogChannels(
    'space-test',
    { offer() {}, sendIce() {} },
    params => params.peerId === 'loading' ? pendingFirstPage.promise : page(),
    () => ({
      createDataChannel() {
        const dc = {
          readyState: 'open',
          bufferedAmount: 0,
          sent: [],
          send(bytes) { this.sent.push(decode(bytes)); },
          close() { this.readyState = 'closed'; },
        };
        peers.set(created, dc);
        return dc;
      },
      async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
      async setLocalDescription(d) { this.localDescription = d; },
      async setRemoteDescription() {},
      close() {},
    }),
    async () => JSON.stringify({ ...result, status: 'applied', revision: '9007199254740996' }),
    rev => hostCallbacks.push(rev),
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (const peerId of ['reader1', 'reader2', 'loading', 'idle']) {
    created = peerId;
    channels.handle({ type: 'admitted', peerId, publicKeyB64: peerId });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
  }
  await tick();
  for (const peer of peers.values()) peer.onopen();

  await peers.get('reader1').onmessage({ data: encode(request) });
  await peers.get('reader2').onmessage({ data: encode(request) });
  const loadingPromise = peers.get('loading').onmessage({ data: encode(request) });

  // Local edit above Number.MAX_SAFE_INTEGER notifies subscribed readers only, never fires onCatalogChanged
  assert.equal(channels.notifyCatalogChanged('9007199254740994'), true);
  assert.deepEqual(hostCallbacks, []);
  assert.deepEqual(peers.get('idle').sent, []);
  assert.deepEqual(peers.get('reader1').sent.slice(1), [{ type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' }]);
  assert.deepEqual(peers.get('reader2').sent.slice(1), [{ type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' }]);
  assert.deepEqual(peers.get('loading').sent, []);

  // Duplicate, stale, and invalid revisions (including > u64::MAX) are ignored
  for (const bad of ['9007199254740994', '9007199254740993', '09007199254740995', '-1', '18446744073709551616', '', 9007199254740995, null]) {
    assert.equal(channels.notifyCatalogChanged(bad), false);
  }
  assert.equal(peers.get('reader1').sent.length, 2);

  // Concurrent first-page reader catches up once its initial snapshot is sent
  pendingFirstPage.resolve(await page());
  await loadingPromise;
  assert.deepEqual(peers.get('loading').sent.slice(1), [{ type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' }]);

  // Guest move at rev ...996 notifies everyone AND fires onCatalogChanged once; duplicate notify is ignored
  await peers.get('reader1').onmessage({ data: moveFrame });
  assert.deepEqual(hostCallbacks, ['9007199254740996']);
  assert.equal(channels.notifyCatalogChanged('9007199254740996'), false);
  assert.deepEqual(
    peers.get('reader2').sent.slice(1),
    [
      { type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' },
      { type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740996' },
    ],
  );

  // Exact u64::MAX compares accurately with BigInt
  assert.equal(channels.notifyCatalogChanged('18446744073709551615'), true);
  assert.deepEqual(
    peers.get('reader2').sent.at(-1),
    { type: 'SPACE_CATALOG_CHANGED', revision: '18446744073709551615' },
  );

  // After close(), notifyCatalogChanged is ignored
  channels.close();
  assert.equal(channels.notifyCatalogChanged('18446744073709551615'), false);
});

test('reader fetching a newer revision ahead of a local event does not suppress notifying older reader', async t => {
  const peers = new Map();
  let created;
  let serveRevision = '5';
  const channels = hostCatalogChannels(
    'space-test',
    { offer() {}, sendIce() {} },
    async () => JSON.stringify({ type: 'SPACE_CATALOG_SNAPSHOT', revision: serveRevision }),
    () => ({
      createDataChannel() {
        const dc = {
          readyState: 'open',
          bufferedAmount: 0,
          sent: [],
          send(bytes) { this.sent.push(decode(bytes)); },
          close() { this.readyState = 'closed'; },
        };
        peers.set(created, dc);
        return dc;
      },
      async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
      async setLocalDescription(d) { this.localDescription = d; },
      async setRemoteDescription() {},
      close() {},
    }),
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (const peerId of ['older', 'newer']) {
    created = peerId;
    channels.handle({ type: 'admitted', peerId, publicKeyB64: peerId });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
  }
  await tick();
  for (const peer of peers.values()) peer.onopen();

  await peers.get('older').onmessage({ data: encode(request) });
  serveRevision = '6';
  await peers.get('newer').onmessage({ data: encode(request) });

  assert.equal(channels.notifyCatalogChanged('6'), true);
  assert.deepEqual(peers.get('older').sent.slice(1), [{ type: 'SPACE_CATALOG_CHANGED', revision: '6' }]);
  assert.deepEqual(peers.get('newer').sent.slice(1), []);
});

const zoneOp = '{"op_id":"op-zone-1","base_item_revision":9007199254740993}';
const zoneFrame = encode({ type: 'SPACE_ZONE_COMMAND', operation: zoneOp, peerId: 'fake', peerKey: 'fake' });
const zoneResultBase = { type: 'SPACE_ZONE_RESULT', id: 'op-zone-1' };
const v2Page = async (extra: Record<string, unknown> = {}) => JSON.stringify({
  type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
  space_id: 'space-network', access_generation: '7', revision: '9007199254740993',
  space: { title: 'Studio', preferred_view: 'board' }, offset: 0, zones: [], items: [], ...extra,
});
const setupZone = (
  t: test.TestContext,
  pageFn: (request: any) => Promise<string>,
  zoneFn?: (request: any) => Promise<string>,
  onCatalogChanged?: (rev: string) => void,
  spaceId = 'space-network',
) => {
  const sent: Uint8Array[] = [];
  const dc = {
    readyState: 'open', bufferedAmount: 0,
    send(data: Uint8Array) { sent.push(data); },
    close() { this.readyState = 'closed'; },
  };
  const pc = {
    sctp: { maxMessageSize: 16384 },
    createDataChannel() { return dc; },
    async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
    async setLocalDescription(desc: any) { this.localDescription = desc; },
    async setRemoteDescription(desc: any) { this.remoteDescription = desc; },
    async addIceCandidate() {},
    close() { this.closed = true; },
    closed: false,
  };
  const channels = hostCatalogChannels(spaceId, { offer() {}, sendIce() {} }, pageFn, () => pc as any,
    undefined, onCatalogChanged, zoneFn);
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  channels.handle({ type: 'admitted', peerId: 'guest', publicKeyB64: 'pinned-key' });
  const open = async () => {
    channels.handle({ type: 'answer', peerId: 'guest', sdp: 'answer' });
    await tick();
    dc.onopen();
  };
  return { pc, dc, sent, open, channels };
};

test('v2 snapshot advertises zone_commands_version 1 and guest reader ignores it', async t => {
  const { dc, sent, open } = setupZone(t, () => v2Page());
  await open();
  const snapshots: any[] = [];
  let delivery: any;
  const reader = catalogReader(bytes => { delivery = dc.onmessage({ data: bytes.buffer }); },
    catalog => snapshots.push(catalog), undefined, 'space-network');
  reader.refresh();
  await delivery;
  assert.equal(decode(sent[0]).zone_commands_version, 1);
  reader.read(sent[0].buffer);
  assert.equal(snapshots.length, 1);
  assert.equal(snapshots[0].revision, '9007199254740993');
});

test('host rejects invalid zone_commands_version and blocks SPACE_ZONE_COMMAND before v2 sync or on v1', async t => {
  for (const [pageFn, req] of [
    [() => v2Page({ zone_commands_version: 2 }), { ...request, catalog_version: 2 }],
    [() => v2Page({ zone_commands_version: '1' }), { ...request, catalog_version: 2 }],
    [async () => JSON.stringify({ type: 'SPACE_CATALOG_SNAPSHOT', revision: '1', zone_commands_version: 1 }), request],
  ] as const) {
    const { dc, sent, open } = setupZone(t, pageFn);
    await open();
    await dc.onmessage({ data: encode(req) });
    assert.equal(sent.length, 0);
    assert.equal(dc.readyState, 'closed');
  }

  for (const [syncReq, openFirst] of [
    [null, false],
    [null, true],
    [request, true],
  ] as const) {
    let calls = 0;
    const { dc, open } = setupZone(t, syncReq === request ? page : () => v2Page(), async () => {
      calls++;
      return JSON.stringify({ ...zoneResultBase, status: 'applied', revision: '9007199254740994' });
    });
    if (openFirst) await open();
    if (syncReq) await dc.onmessage({ data: encode(syncReq) });
    await dc.onmessage({ data: zoneFrame });
    assert.equal(calls, 0);
    assert.equal(dc.readyState, 'closed');
  }
});

test('v2 without zone support on any page stays readable but never dispatches a zone write', async t => {
  for (const versions of [[undefined], [1, undefined], [undefined, 1], [1, 1]]) {
    let calls = 0;
    const { dc, sent, open } = setupZone(t, ({ offset }) => v2Page({
      offset, next: offset + 1 < versions.length ? offset + 1 : undefined,
      zone_commands_version: versions[offset],
    }), async () => {
      calls++;
      return JSON.stringify({ ...zoneResultBase, status: 'denied' });
    });
    await open();
    const sync = { ...request, catalog_version: 2 };
    await dc.onmessage({ data: encode(sync) });
    if (versions.length === 2) {
      await dc.onmessage({ data: encode({ ...sync, offset: 1, revision: '9007199254740993', access_generation: '7' }) });
    }
    assert.equal(sent.length, versions.length);
    assert.equal(dc.readyState, 'open');
    await dc.onmessage({ data: zoneFrame });
    const supported = versions.every(version => version === 1);
    assert.equal(calls, supported ? 1 : 0);
    assert.equal(dc.readyState, supported ? 'open' : 'closed');
  }
});

test('SPACE_ZONE_COMMAND preserves raw JSON, enforces status/revision rules, and orders result before change', async t => {
  for (const status of ['applied', 'duplicate', 'conflict', 'denied'] as const) {
    const calls: any[] = [];
    const hostRevs: string[] = [];
    const { dc, sent, open } = setupZone(t, () => v2Page(), async req => {
      calls.push(req);
      return JSON.stringify({
        ...zoneResultBase, status,
        ...(status === 'denied' ? {} : { revision: '9007199254740994' }),
      });
    }, rev => hostRevs.push(rev));
    await open();
    await dc.onmessage({ data: encode({ ...request, catalog_version: 2 }) });
    await dc.onmessage({ data: zoneFrame });
    assert.deepEqual(calls, [{
      spaceId: 'space-network', peerId: 'guest', peerKey: 'pinned-key', operationJson: zoneOp,
    }]);
    const expectedOut = status === 'denied'
      ? [{ ...zoneResultBase, status }]
      : status === 'applied'
        ? [{ ...zoneResultBase, status, revision: '9007199254740994' }, { type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' }]
        : [{ ...zoneResultBase, status, revision: '9007199254740994' }];
    assert.deepEqual(sent.slice(1).map(decode), expectedOut);
    assert.deepEqual(hostRevs, status === 'applied' ? ['9007199254740994'] : []);
    assert.equal(dc.readyState, 'open');
  }
});

test('SPACE_ZONE_COMMAND fails closed on oversized frames, bad ids, or invalid revision fields', async t => {
  const badReplies = [
    { ...zoneResultBase, status: 'applied' },
    { ...zoneResultBase, status: 'duplicate' },
    { ...zoneResultBase, status: 'conflict', revision: '18446744073709551616' },
    { ...zoneResultBase, status: 'denied', revision: '2' },
    { type: 'SPACE_ZONE_RESULT', id: 'bad|id', status: 'denied' },
    { type: 'SPACE_ZONE_RESULT', id: '   ', status: 'denied' },
    { type: 'SPACE_ZONE_RESULT', id: 'a'.repeat(129), status: 'denied' },
  ];
  for (const reply of badReplies) {
    const { dc, sent, open } = setupZone(t, () => v2Page(), async () => JSON.stringify(reply));
    await open();
    await dc.onmessage({ data: encode({ ...request, catalog_version: 2 }) });
    await dc.onmessage({ data: zoneFrame });
    assert.equal(sent.length, 1);
    assert.equal(dc.readyState, 'closed');
  }
  const { dc, open } = setupZone(t, () => v2Page(), async () => { throw new Error('boom'); });
  await open();
  await dc.onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  await dc.onmessage({ data: encode({ type: 'SPACE_ZONE_COMMAND', operation: 'x'.repeat(4097) }) });
  assert.equal(dc.readyState, 'closed');
});

test('departing or replaced zone command sender gets no reply while remaining reader and host are notified', async t => {
  const peers = new Map<string, any>();
  const pending = Promise.withResolvers<string>();
  const hostRevs: string[] = [];
  let created = '';
  const channels = hostCatalogChannels('space-network', { offer() {}, sendIce() {} }, () => v2Page(), () => ({
    sctp: { maxMessageSize: 16384 },
    createDataChannel() {
      const dc = {
        readyState: 'open', bufferedAmount: 0, sent: [] as any[],
        send(bytes: Uint8Array) { this.sent.push(decode(bytes)); },
        close() { this.readyState = 'closed'; },
      };
      peers.set(created, dc);
      return dc;
    },
    async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
    async setLocalDescription(d: any) { this.localDescription = d; },
    async setRemoteDescription() {}, close() {},
  }) as any, undefined, rev => hostRevs.push(rev), () => pending.promise);
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (const peerId of ['writer', 'reader']) {
    created = peerId;
    channels.handle({ type: 'admitted', peerId, publicKeyB64: peerId });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
  }
  await tick();
  for (const dc of peers.values()) dc.onopen();
  await peers.get('writer').onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  await peers.get('reader').onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  const oldWriter = peers.get('writer');
  const write = oldWriter.onmessage({ data: zoneFrame });
  await tick();
  // Replace writer's connection before the native write resolves.
  created = 'writer';
  channels.handle({ type: 'admitted', peerId: 'writer', publicKeyB64: 'writer-new' });
  channels.handle({ type: 'answer', peerId: 'writer', sdp: 'v=0' });
  await tick();
  const newWriter = peers.get('writer');
  newWriter.onopen();
  pending.resolve(JSON.stringify({ ...zoneResultBase, status: 'applied', revision: '9007199254740994' }));
  await write;
  assert.equal(oldWriter.sent.length, 1);
  assert.equal(newWriter.sent.length, 0);
  assert.deepEqual(hostRevs, ['9007199254740994']);
  assert.deepEqual(peers.get('reader').sent.slice(1), [{ type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740994' }]);
});

test('hostCatalogChannels emits zone_delta to completed v2 peers, preserves ACK order, and falls back on overflow/lag/error', async t => {
  const peers = new Map<string, any>();
  const changeCalls: any[] = [];
  let created = '';
  let currentRev = '9007199254740993';
  const mkPage = () => JSON.stringify({
    type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
    space_id: 'space-network', revision: currentRev, access_generation: '7',
    space: { title: 'Studio', preferred_view: 'board' }, zones: [], items: [], offset: 0,
  });
  const mkDelta = (base: string, rev: string, bx: number, by: number) => JSON.stringify({
    type: 'SPACE_CATALOG_CHANGED', base, revision: rev,
    zone_delta: {
      version: 1, kind: 'move_zone', access_generation: '7', zone_id: 'zone-alpha',
      base_zone_revision: '3', zone_revision: '4', board_x: bx, board_y: by, items: [],
    },
  });
  let nextChange = async (req: any) => {
    changeCalls.push(req);
    return mkDelta(req.baseRevision, String(BigInt(req.baseRevision) + 1n), 42, -13);
  };
  const channels = hostCatalogChannels(
    'space-network', { offer() {}, sendIce() {} }, () => mkPage(),
    () => ({
      sctp: { maxMessageSize: 16384 },
      createDataChannel() {
        const dc = {
          readyState: 'open', bufferedAmount: 0, sent: [] as any[],
          send(bytes: Uint8Array) { this.sent.push(decode(bytes)); },
          close() { this.readyState = 'closed'; },
        };
        peers.set(created, dc);
        return dc;
      },
      async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
      async setLocalDescription(d: any) { this.localDescription = d; },
      async setRemoteDescription() {}, close() {},
    }) as any,
    undefined, undefined,
    async () => {
      currentRev = '9007199254740994';
      return JSON.stringify({ ...zoneResultBase, status: 'applied', revision: currentRev });
    },
    req => nextChange(req),
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (const peerId of ['writer', 'reader']) {
    created = peerId;
    channels.handle({ type: 'admitted', peerId, publicKeyB64: `key-${peerId}` });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
  }
  await tick();
  for (const dc of peers.values()) dc.onopen();
  await peers.get('writer').onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  await peers.get('reader').onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  await peers.get('writer').onmessage({ data: zoneFrame });
  await tick();
  await tick();

  assert.equal(changeCalls.length, 2);
  const wMsgs = peers.get('writer').sent.slice(1);
  assert.equal(wMsgs[0].type, 'SPACE_ZONE_RESULT');
  assert.equal(wMsgs[1].type, 'SPACE_CATALOG_CHANGED');
  assert.equal(wMsgs[1].zone_delta?.kind, 'move_zone');
  const rMsgs = peers.get('reader').sent.slice(1);
  assert.equal(rMsgs.length, 1);
  assert.equal(rMsgs[0].zone_delta?.kind, 'move_zone');

  // Plain fallback from native policy does NOT advance sentRevision; next change sends plain notice.
  nextChange = async () => JSON.stringify({ type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740995' });
  channels.notifyCatalogChanged('9007199254740995');
  await tick();
  await tick();
  assert.deepEqual(peers.get('reader').sent.at(-1), { type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740995' });

  const callsBeforeLag = changeCalls.length;
  channels.notifyCatalogChanged('9007199254740996');
  await tick();
  assert.equal(changeCalls.length, callsBeforeLag, 'lagged reader skips native delta call and gets plain notice');
  assert.deepEqual(peers.get('reader').sent.at(-1), { type: 'SPACE_CATALOG_CHANGED', revision: '9007199254740996' });

  // Native change error (e.g. revoked) closes that peer channel without affecting others.
  currentRev = '9007199254740996';
  await peers.get('writer').onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  await peers.get('reader').onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  nextChange = async req => {
    if (req.peerId === 'writer') throw new Error('revoked');
    return mkDelta(req.baseRevision, '9007199254740997', 1, 2);
  };
  channels.notifyCatalogChanged('9007199254740997');
  await tick();
  await tick();
  assert.equal(peers.get('writer').readyState, 'closed');
  assert.equal(peers.get('reader').readyState, 'open');
  assert.equal(peers.get('reader').sent.at(-1).zone_delta?.kind, 'move_zone');
});

test('cursor DCEP requires complete v2, native identity and a current connection', async t => {
  let generation = "7";
  const events = [], auth = [];
  const { pc, dc, open, channels, sent } = setup(t, () => v2Page({ cursor_version: 1, access_generation: generation }),
    undefined, undefined, 'space-network', {
      async participants(request) {
        auth.push(request);
        return { ownerId: 'org', ownerName: 'Owner', name: 'Den', role: 'member',
          generation, expiresAtMs: null };
      },
      onCursor: frame => events.push(frame),
    });
  const side = () => ({
    label: 'downdone-space-cursor-v1', ordered: false, maxRetransmits: 0, maxPacketLifeTime: null,
    readyState: 'open', bufferedAmount: 0, sent: [],
    send(bytes) { this.sent.push(decode(bytes)); },
    close() { this.readyState = 'closed'; },
  });
  await open();
  const early = side();
  pc.ondatachannel({ channel: early });
  assert.equal(early.readyState, 'closed');
  await dc.onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  const reliable = { ...side(), ordered: true };
  pc.ondatachannel({ channel: reliable });
  assert.equal(reliable.readyState, 'closed');
  const stream = side();
  pc.ondatachannel({ channel: stream });
  await tick();
  assert.deepEqual(auth, [{ spaceId: 'space-network', peerId: 'guest', peerKey: 'pinned-key' }]);
  const point = { type: 'SPACE_CURSOR', v: 1, seq: 1, x: 1.25, y: -3 };
  stream.onmessage({ data: encode({ ...point, name: 'Fake' }) });
  stream.onmessage({ data: encode(point) });
  assert.equal(events.length, 1);
  assert.equal(events[0].name, 'Den');
  assert.equal(events[0].peer_id, 'guest');
  assert.equal(channels.publishCursor(12, 34), true);
  assert.equal(stream.sent[0].peer_id, 'org');
  assert.equal(sent.length, 1);
  const stale = stream.onmessage;
  generation = "8";
  await dc.onmessage({ data: encode({ ...request, catalog_version: 2 }) });
  await tick();
  assert.equal(stream.readyState, 'open');
  stale({ data: encode({ ...point, seq: 3 }) });
  stream.onmessage({ data: encode({ ...point, seq: 2 }) });
  assert.equal(events.at(-1).seq, 2);
  channels.remove('guest');
  assert.equal(stream.readyState, 'closed');
  assert.equal(events.at(-1).hide, true);
  stale({ data: encode({ ...point, seq: 2 }) });
  assert.equal(events.length, 4);
  assert.equal(auth.length, 2);
});

test('Windows host drag: Phase 4 parity with real connectSpaceGuest, contention, expiry, lost preview, races and cap',
  { timeout: 10000 }, async t => {
    const { connectSpaceGuest } = await import('../src/p2p/spaceGuestChannel.ts');
    const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
    const { randomBytes } = await import('node:crypto');
    const { EventEmitter, on } = await import('node:events');

    let hostNow = 1000;
    let timerSeq = 0;
    const timers = new Map<number, { fn: () => void; at: number }>();
    const advanceHost = (ms: number) => {
      hostNow += ms;
      for (const [id, job] of [...timers.entries()]) {
        if (job.at <= hostNow) {
          timers.delete(id);
          job.fn();
        }
      }
    };

    const spaceId = 'space-host-drag';
    let docRevision = 10n;
    let docGeneration = '7';
    let opLogCount = 0;
    const appliedOpIds = new Set<string>();
    const loose = {
      item_id: 'loose-1',
      author_device_id: 'org',
      kind: 'note',
      title: 'LooseNote',
      item_revision: '9007199254740993',
      access_generation: '7',
      board_x: 500,
      board_y: 100,
      board_width: 200,
      board_height: 100,
      board_z_index: 3,
    };
    const freeTwo = {
      item_id: 'loose-2',
      author_device_id: 'org',
      kind: 'note',
      title: 'LooseTwo',
      item_revision: '1',
      access_generation: '7',
      board_x: 10,
      board_y: 20,
      board_width: 180,
      board_height: 90,
      board_z_index: 1,
    };
    const zoneItem = {
      zone_id: 'z-1', title: 'Zone', revision: '1',
      board_x: 0, board_y: 0, board_width: 300, board_height: 200, board_z_index: 0,
    };
    const peerMeta = new Map<string, { role: 'member' | 'viewer'; name: string; key: string }>();
    const dragTargetCalls: Array<Record<string, unknown>> = [];
    const cursorAuthCalls: Array<Record<string, unknown>> = [];
    const moveCalls: Array<Record<string, unknown>> = [];
    const zoneCalls: Array<Record<string, unknown>> = [];
    let delayNextMove: PromiseWithResolvers<void> | undefined;
    let delayNextDragTarget: PromiseWithResolvers<void> | undefined;
    let forceZoneDenied = false;

    const waitFor = async (pred: () => boolean, label: string) => {
      for (let i = 0; i < 200; i++) {
        if (pred()) return;
        await tick();
      }
      assert.fail(`Timed out waiting for: ${label}`);
    };
    const hostSideCatalog = new Map<string, { dc: any; pc: any; side?: any }>();
    let pendingCreatedId = '';

    const channels = hostCatalogChannels(
      spaceId,
      { offer() {}, sendIce() {} },
      async req => {
        const items = [
          { ...loose, access_generation: docGeneration },
          { ...freeTwo, access_generation: docGeneration },
        ];
        if (req.catalogVersion === 2) {
          return JSON.stringify({
            type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
            zone_commands_version: 1, cursor_version: 1, drag_version: 1,
            space_id: spaceId, revision: String(docRevision), access_generation: docGeneration,
            space: { title: 'HostDrag', preferred_view: 'board' }, offset: 0,
            zones: [zoneItem], items,
          });
        }
        return JSON.stringify({
          type: 'SPACE_CATALOG_SNAPSHOT', revision: String(docRevision),
          space: { title: 'HostDrag', preferred_view: 'board' }, offset: 0,
          items: items.map(({ item_id }) => ({ item_id })),
        });
      },
      () => {
        const id = pendingCreatedId;
        const dc: any = {
          readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
          onopen: null, onclose: null, onerror: null, onmessage: null,
          send(bytes: Uint8Array) {
            const wire = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
            hostSideCatalog.get(id)?.guestDc?.onmessage?.({ data: wire });
          },
          close() { this.readyState = 'closed'; },
        };
        const pc: any = {
          sctp: { maxMessageSize: 16384 },
          closed: false,
          ondatachannel: null,
          createDataChannel(label: string) {
            assert.equal(label, 'downdone-space-v1');
            return dc;
          },
          async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
          async setLocalDescription(d: any) { this.localDescription = d; },
          async setRemoteDescription(d: any) { this.remoteDescription = d; },
          async addIceCandidate() {},
          close() { this.closed = true; },
        };
        hostSideCatalog.set(id, { dc, pc });
        return pc;
      },
      async req => {
        moveCalls.push(req);
        if (delayNextMove) {
          const gate = delayNextMove;
          delayNextMove = undefined;
          await gate.promise;
        }
        const meta = peerMeta.get(req.peerId);
        if (!meta || meta.role !== 'member' || meta.key !== req.peerKey) {
          return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: JSON.parse(req.operationJson).op_id, status: 'denied' });
        }
        const op = JSON.parse(req.operationJson);
        if (appliedOpIds.has(op.op_id)) {
          return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'duplicate' });
        }
        const baseDigits = (/"base_item_revision":(0|[1-9]\d{0,19})/.exec(req.operationJson) ?? [])[1];
        const genDigits = (/"access_generation":(0|[1-9]\d{0,19})/.exec(req.operationJson) ?? [])[1];
        const key = await crypto.subtle.importKey('raw', Buffer.from(meta.key, 'base64url'),
          { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
        const canonical = await canonicalOperationBytes({
          ...op, base_item_revision: baseDigits, access_generation: genDigits,
        });
        const sigOk = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key,
          Buffer.from(op.signature_b64, 'base64url'), canonical);
        if (!sigOk || genDigits !== docGeneration || op.author_device_id !== req.peerId) {
          return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'denied' });
        }
        const target = op.target_item_id === 'loose-1' ? loose : freeTwo;
        if (baseDigits !== target.item_revision) {
          return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'conflict' });
        }
        const bp = JSON.parse(op.payload_json).board_position;
        target.board_x = bp.x;
        target.board_y = bp.y;
        target.item_revision = String(BigInt(target.item_revision) + 1n);
        docRevision += 1n;
        opLogCount += 1;
        appliedOpIds.add(op.op_id);
        return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'applied', revision: String(docRevision) });
      },
      undefined,
      async req => {
        zoneCalls.push(req);
        const op = JSON.parse(req.operationJson);
        if (forceZoneDenied) return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
        return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
      },
      undefined,
      {
        async participants(req) {
          cursorAuthCalls.push(req);
          const meta = peerMeta.get(req.peerId)!;
          return {
            ownerId: 'org', ownerName: 'Owner', name: meta.name, role: meta.role,
            generation: docGeneration, expiresAtMs: null,
          };
        },
      },
      {
        clock: {
          now: () => hostNow,
          schedule: (fn, ms) => {
            const id = ++timerSeq;
            timers.set(id, { fn, at: hostNow + ms });
            return id as unknown as ReturnType<typeof setTimeout>;
          },
          cancel: id => { timers.delete(id as unknown as number); },
        },
        async target(req) {
          dragTargetCalls.push(req);
          if (delayNextDragTarget) {
            const gate = delayNextDragTarget;
            delayNextDragTarget = undefined;
            await gate.promise;
          }
          const meta = peerMeta.get(req.peerId);
          const target = req.itemId === 'loose-1' ? loose : req.itemId === 'loose-2' ? freeTwo : undefined;
          const allowed = Boolean(meta && meta.role === 'member' && meta.key === req.peerKey &&
            target && target.item_revision === req.revision);
          return {
            allowed,
            generation: docGeneration,
            expiresAtMs: null,
            version: req.revision,
          };
        },
      },
    );
    t.after(channels.close);
    channels.handle({ type: 'ready', iceServers: [] });

    const connectGuestPeer = async (name: string, role: 'member' | 'viewer') => {
      const events: GuestChannelEvent[] = [];
      const bus = new EventEmitter();
      const outgoing = on(bus, 'join');
      const socket = { send: (raw: string) => bus.emit('join', JSON.parse(raw)), close() {} };
      const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void })
        .onmessage({ data: JSON.stringify(msg) });
      let guestCursor: any;
      let hostCursor: any;
      let guestClock = 1000;
      let dropNextPreview = false;
      let peerId = '';
      let publicKeyB64 = '';
      let hostDc: any;
      let hostPc: any;

      const guestDc: any = {
        label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
        readyState: 'open', binaryType: 'arraybuffer',
        onopen: null, onclose: null, onerror: null, onmessage: null,
        send(bytes: Uint8Array) {
          const copy = new Uint8Array(bytes);
          void hostDc.onmessage({ data: copy.buffer });
        },
        close() { this.readyState = 'closed'; },
      };
      const guestPc: any = {
        sctp: { maxMessageSize: 16384 },
        ondatachannel: null,
        close() { this.closed = true; },
        createDataChannel(label: string, config: RTCDataChannelInit) {
          assert.equal(label, 'downdone-space-cursor-v1');
          assert.deepEqual(config, { ordered: false, maxRetransmits: 0 });
          guestCursor = {
            readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
            onmessage: null, onclose: null, onerror: null,
            send(bytes: Uint8Array) {
              if (dropNextPreview) {
                dropNextPreview = false;
                return;
              }
              const copy = new Uint8Array(bytes);
              hostCursor?.onmessage?.({ data: copy.buffer });
            },
            close() { this.readyState = 'closed'; hostCursor?.onclose?.(); },
          };
          hostCursor = {
            label: 'downdone-space-cursor-v1', ordered: false, maxRetransmits: 0, maxPacketLifeTime: null,
            readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
            onmessage: null, onclose: null, onerror: null,
            send(bytes: Uint8Array) {
              const copy = new Uint8Array(bytes);
              guestCursor?.onmessage?.({ data: copy.buffer });
            },
            close() { this.readyState = 'closed'; },
          };
          hostPc.ondatachannel({ channel: hostCursor });
          return guestCursor;
        },
      };

      const guest = connectSpaceGuest(
        `https://dd.denbych.com/space/${spaceId}?i=test#${randomBytes(32).toString('base64url')}`,
        name, '0023', e => events.push(e),
        () => guestPc as unknown as RTCPeerConnection,
        () => socket as unknown as WebSocket,
        { dragClock: { now: () => guestClock } },
      );
      t.after(guest.close);
      incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
      const req = (await outgoing.next()).value[0];
      peerId = req.deviceId;
      publicKeyB64 = req.publicKeyB64;
      peerMeta.set(peerId, { role, name, key: publicKeyB64 });
      pendingCreatedId = peerId;
      channels.handle({ type: 'admitted', peerId, publicKeyB64 });
      channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
      await tick();
      const entry = hostSideCatalog.get(peerId)!;
      hostDc = entry.dc;
      hostPc = entry.pc;
      (entry as any).guestDc = guestDc;
      hostDc.onopen();
      incoming({ type: 'SPACE_JOIN_PENDING', peerId, iceServers: [] });
      incoming({ type: 'SPACE_ADMITTED', peerId, role, organizerDeviceId: 'org', organizerPublicKeyB64: 'org-key' });
      guestPc.ondatachannel({ channel: guestDc });
      await tick();
      await tick();
      await tick();
      const catalog = () => events.filter((e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog').at(-1)!.catalog;
      const dragEvents = () => events.filter((e): e is Extract<GuestChannelEvent, { type: 'drag' }> => e.type === 'drag').map(e => e.drag);
      const moveResults = () => events.filter((e): e is Extract<GuestChannelEvent, { type: 'moveResult' }> => e.type === 'moveResult');
      return {
        guest, events, catalog, dragEvents, moveResults,
        peerId, hostDc, guestDc,
        dropNextPreview: () => { dropNextPreview = true; },
        advanceClock: (ms: number) => { guestClock += ms; },
        sendRaw: (msg: unknown) => hostDc.onmessage({ data: encode(msg) }),
        sendRawPreview: (msg: unknown) => hostCursor?.onmessage?.({ data: encode(msg) }),
        latestLoose: () => catalog().items.find(i => i.item_id === 'loose-1')!,
        latestTwo: () => catalog().items.find(i => i.item_id === 'loose-2')!,
      };
    };

    const a = await connectGuestPeer('WriterA', 'member');
    const b = await connectGuestPeer('WriterB', 'member');
    const obs = await connectGuestPeer('Viewer', 'viewer');

    // Connect an unsubscribed v2 peer to confirm it receives zero drag events or previews.
    pendingCreatedId = 'unsub';
    peerMeta.set('unsub', { role: 'member', name: 'Unsub', key: 'k-unsub' });
    channels.handle({ type: 'admitted', peerId: 'unsub', publicKeyB64: 'k-unsub' });
    channels.handle({ type: 'answer', peerId: 'unsub', sdp: 'v=0' });
    await tick();
    const unsubEntry = hostSideCatalog.get('unsub')!;
    const unsubSent: Record<string, unknown>[] = [];
    (unsubEntry as any).guestDc = { onmessage: ({ data }: { data: ArrayBuffer }) => unsubSent.push(decode(data)) };
    unsubEntry.dc.onopen();
    await unsubEntry.dc.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    // Raw BEGIN from unsubscribed peer is ignored.
    await unsubEntry.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', item_id: 'loose-1', revision: loose.item_revision }) });
    assert.equal(unsubSent.some(m => m.type === 'SPACE_DRAG_EVENT'), false);

    // Connect a legacy v1 member peer to confirm drag_version/cursor_version are omitted and drag messages ignored.
    pendingCreatedId = 'legacy-v1';
    peerMeta.set('legacy-v1', { role: 'member', name: 'LegacyV1', key: 'k-legacy-v1' });
    channels.handle({ type: 'admitted', peerId: 'legacy-v1', publicKeyB64: 'k-legacy-v1' });
    channels.handle({ type: 'answer', peerId: 'legacy-v1', sdp: 'v=0' });
    await tick();
    const legacyEntry = hostSideCatalog.get('legacy-v1')!;
    const legacySent: Record<string, unknown>[] = [];
    (legacyEntry as any).guestDc = { onmessage: ({ data }: { data: ArrayBuffer }) => legacySent.push(decode(data)) };
    legacyEntry.dc.onopen();
    await legacyEntry.dc.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 1 }) });
    const legacySnapshot = legacySent.find(m => m.type === 'SPACE_CATALOG_SNAPSHOT');
    assert.ok(legacySnapshot);
    assert.equal('drag_version' in legacySnapshot, false);
    assert.equal('cursor_version' in legacySnapshot, false);
    await legacyEntry.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_SUBSCRIBE' }) });
    await legacyEntry.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', item_id: 'loose-1', revision: loose.item_revision }) });
    assert.equal(legacySent.some(m => m.type === 'SPACE_DRAG_EVENT'), false);

    // 1. WriterA granted, WriterB denied only to WriterB, Viewer raw begin denied only to Viewer,
    // ordinary move & zone command on locked card denied, zero writes during preview.
    assert.equal(a.guest.dragSubscribed(), true);
    assert.equal(b.guest.dragSubscribed(), true);
    assert.equal(obs.guest.dragSubscribed(), true);
    assert.equal(a.guest.beginDrag(a.latestLoose()), true);
    await tick(); await tick();
    const oldToken = a.dragEvents().find(e => e.status === 'granted')!.token;
    assert.match(oldToken, /^[1-9]\d*$/);
    assert.equal(b.dragEvents().find(e => e.status === 'granted')?.token, oldToken);
    assert.equal(obs.dragEvents().find(e => e.status === 'granted')?.token, oldToken);
    assert.equal(unsubSent.some(m => m.type === 'SPACE_DRAG_EVENT'), false);

    assert.equal(b.guest.beginDrag(b.latestLoose()), true);
    await tick(); await tick();
    assert.equal(b.dragEvents().at(-1)?.status, 'denied');
    assert.equal(b.dragEvents().at(-1)?.token, '0');
    assert.equal(a.dragEvents().some(e => e.status === 'denied'), false);
    assert.equal(obs.dragEvents().some(e => e.status === 'denied'), false);

    // Raw SPACE_DRAG_BEGIN from Viewer -> denied only to Viewer.
    obs.sendRaw({ type: 'SPACE_DRAG_BEGIN', item_id: 'loose-1', revision: loose.item_revision });
    await tick(); await tick();
    assert.equal(obs.dragEvents().at(-1)?.status, 'denied');
    assert.equal(obs.dragEvents().at(-1)?.token, '0');

    // Ordinary move without drag_token on locked card -> denied (0 Rust move calls).
    const moveCallsBefore = moveCalls.length;
    const bypassId = await b.guest.move(b.latestLoose(), 600, 120);
    await tick(); await tick();
    assert.deepEqual(b.moveResults().at(-1), { type: 'moveResult', id: bypassId, status: 'denied' });
    assert.equal(moveCalls.length, moveCallsBefore);

    // Zone command targeting locked card -> denied without revision (0 Rust zone calls).
    const zoneCallsBefore = zoneCalls.length;
    const zoneBlockedId = 'op-zone-blocked';
    b.sendRaw({
      type: 'SPACE_ZONE_COMMAND',
      operation: JSON.stringify({ op_id: zoneBlockedId, target_item_id: 'loose-1', action: 'move_canvas_item' }),
    });
    await tick();
    assert.equal(zoneCalls.length, zoneCallsBefore);

    // Preview relay with 50 ms throttle, ±1e7, zero IPC/doc reads, zero opLog writes.
    const authBefore = cursorAuthCalls.length;
    const targetCallsBefore = dragTargetCalls.length;
    assert.equal(a.guest.previewDrag(oldToken, -500.25, 145.5), true);
    assert.equal(a.guest.previewDrag(oldToken, 1, 2), false); // guest-side 50 ms throttle
    // Raw preview flood at same host millisecond is also dropped by host 50 ms limiter.
    a.sendRawPreview({ type: 'SPACE_DRAG_PREVIEW', token: oldToken, seq: '9', x: '999', y: '999' });
    assert.equal(obs.dragEvents().at(-1)?.status, 'preview');
    assert.deepEqual(obs.dragEvents().at(-1)?.point, { x: -500.25, y: 145.5 });
    assert.equal(cursorAuthCalls.length, authBefore);
    assert.equal(dragTargetCalls.length, targetCallsBefore);
    assert.equal(opLogCount, 0);

    // 2. Host 2000 ms expiry broadcasts released, rolls back viewer, 0 writes.
    assert.equal(timers.size, 1);
    advanceHost(1999);
    assert.equal(obs.guest.activeDrags().length, 1);
    advanceHost(1);
    assert.equal(a.dragEvents().at(-1)?.status, 'released');
    assert.equal(b.dragEvents().at(-1)?.status, 'released');
    assert.equal(obs.dragEvents().at(-1)?.status, 'released');
    assert.equal(obs.guest.dragPosition('loose-1')?.x, 500);
    assert.equal(opLogCount, 0);

    // 3. WriterB gets newToken; WriterA sends late finishDrag with oldToken -> denied without harming WriterB.
    assert.equal(b.guest.beginDrag(b.latestLoose()), true);
    await tick(); await tick();
    const newToken = b.dragEvents().filter(e => e.status === 'granted').at(-1)!.token;
    assert.notEqual(newToken, oldToken);
    const lateId = await a.guest.finishDrag(a.latestLoose(), 751.5, -88.25, oldToken);
    await tick(); await tick();
    assert.deepEqual(a.moveResults().at(-1), { type: 'moveResult', id: lateId, status: 'denied' });
    assert.equal(b.guest.activeDrags().length, 1);
    assert.equal(opLogCount, 0);

    // 4. WriterB loses intermediate preview frame -> finishDrag commits once, all converge, replay denied.
    b.dropNextPreview();
    assert.equal(b.guest.previewDrag(newToken, 645, 77), true);
    const commitId = await b.guest.finishDrag(b.latestLoose(), 751.5, -88.25, newToken);
    await waitFor(() => b.moveResults().some(r => r.id === commitId), 'commitId moveResult');
    assert.deepEqual(b.moveResults().at(-1), { type: 'moveResult', id: commitId, status: 'applied' });
    await waitFor(() => obs.latestLoose().board_x === 751.5 && a.latestLoose().board_x === 751.5 && b.latestLoose().board_x === 751.5, 'all peers converged');
    assert.equal(opLogCount, 1);
    assert.equal(loose.board_x, 751.5);
    assert.equal(loose.board_y, -88.25);
    assert.equal(a.guest.activeDrags().length, 0);
    assert.equal(obs.guest.dragPosition('loose-1')?.x, 751.5);
    assert.equal(obs.latestLoose().board_x, 751.5);

    // Replaying released token fails closed even though card is unoccupied.
    const moveCallsAfterCommit = moveCalls.length;
    const replayId = await b.guest.finishDrag(b.latestLoose(), 100, 100, newToken);
    await waitFor(() => b.moveResults().some(r => r.id === replayId), 'replayId moveResult');
    assert.deepEqual(b.moveResults().at(-1), { type: 'moveResult', id: replayId, status: 'denied' });
    assert.equal(moveCalls.length, moveCallsAfterCommit);
    assert.equal(opLogCount, 1);
    await waitFor(() => a.latestLoose().board_x === 751.5 && b.latestLoose().board_x === 751.5, 'post-replay refresh');

    // 5. Cancel and disconnect while dragging -> released to remaining, 0 extra writes.
    assert.equal(a.guest.beginDrag(a.latestLoose()), true);
    await waitFor(() => a.dragEvents().filter(e => e.status === 'granted' && e.peer_id === a.peerId).length === 2, 'cancel grant');
    const cancelToken = a.dragEvents().filter(e => e.status === 'granted' && e.peer_id === a.peerId).at(-1)!.token;
    assert.equal(a.guest.cancelDrag(cancelToken), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'released' && e.token === cancelToken), 'cancel released');
    assert.equal(obs.dragEvents().at(-1)?.status, 'released');
    assert.equal(obs.dragEvents().at(-1)?.token, cancelToken);
    assert.equal(opLogCount, 1);

    assert.equal(a.guest.beginDrag(a.latestLoose()), true);
    await waitFor(() => a.dragEvents().filter(e => e.status === 'granted' && e.peer_id === a.peerId).length === 3, 'disconnect grant');
    const discToken = a.dragEvents().filter(e => e.status === 'granted' && e.peer_id === a.peerId).at(-1)!.token;
    channels.remove(a.peerId);
    assert.equal(b.dragEvents().at(-1)?.status, 'released');
    assert.equal(b.dragEvents().at(-1)?.token, discToken);
    assert.equal(obs.dragEvents().at(-1)?.status, 'released');
    assert.equal(opLogCount, 1);

    // 6. Contention during delayed async move write serializes cleanly (0 races, 1 write).
    const c = await connectGuestPeer('WriterC', 'member');
    assert.equal(b.guest.beginDrag(b.latestTwo()), true);
    await waitFor(() => b.dragEvents().filter(e => e.status === 'granted' && e.item_id === 'loose-2' && e.peer_id === b.peerId).length === 1, 'race grant');
    const raceToken = b.dragEvents().filter(e => e.status === 'granted' && e.item_id === 'loose-2' && e.peer_id === b.peerId).at(-1)!.token;
    const opsBefore = opLogCount;
    const moveGate = Promise.withResolvers<void>();
    delayNextMove = moveGate;
    // Capture the exact signed SPACE_MOVE frame sent by b and all raw SPACE_MOVE_RESULT frames returned to b.
    let capturedRaceFrame: Uint8Array | undefined;
    const origBSend = b.guestDc.send.bind(b.guestDc);
    b.guestDc.send = (bytes: Uint8Array) => {
      const msg = decode(bytes);
      if (msg.type === 'SPACE_MOVE' && msg.drag_token === raceToken) capturedRaceFrame = bytes.slice();
      origBSend(bytes);
    };
    const bRawMoveResults: Record<string, unknown>[] = [];
    const origBOnMessage = b.guestDc.onmessage;
    b.guestDc.onmessage = (event: { data: ArrayBuffer }) => {
      const msg = decode(event.data);
      if (msg.type === 'SPACE_MOVE_RESULT') bRawMoveResults.push(msg);
      origBOnMessage?.(event);
    };
    const raceMove = await b.guest.finishDrag(b.latestTwo(), 44, 55, raceToken);
    b.guestDc.send = origBSend;
    assert.ok(capturedRaceFrame);
    await tick();
    // During in-flight Rust commit, release already arrived before SPACE_MOVE_RESULT.
    assert.equal(b.dragEvents().some(e => e.status === 'released' && e.token === raceToken), true);
    assert.equal(b.moveResults().some(r => r.id === raceMove), false);
    assert.equal(opLogCount, opsBefore);
    const moveCallsInFlight = moveCalls.length;
    // Competing begin, competing ordinary move, and exact packet replay while write is held.
    c.sendRaw({ type: 'SPACE_DRAG_BEGIN', item_id: 'loose-2', revision: '1' });
    const competingMovePromise = c.guest.move(c.latestTwo(), 99, 99);
    const replayBuf = capturedRaceFrame.buffer.slice(capturedRaceFrame.byteOffset, capturedRaceFrame.byteOffset + capturedRaceFrame.byteLength);
    void b.hostDc.onmessage({ data: replayBuf });
    await tick();
    assert.equal(opLogCount, opsBefore);
    assert.equal(moveCalls.length, moveCallsInFlight);
    moveGate.resolve();
    const competingMoveId = await competingMovePromise;
    await waitFor(() => bRawMoveResults.filter(r => r.id === raceMove).length === 2, 'raceMove and replay results');
    await waitFor(() => c.moveResults().some(r => r.id === competingMoveId), 'competingMove result');
    await waitFor(() => c.dragEvents().some(e => e.status === 'denied' && e.item_id === 'loose-2'), 'competing begin denied');
    b.guestDc.onmessage = origBOnMessage;
    assert.equal(bRawMoveResults.filter(r => r.id === raceMove)[0]?.status, 'applied');
    assert.equal(bRawMoveResults.filter(r => r.id === raceMove)[1]?.status, 'denied');
    assert.deepEqual(c.moveResults().find(r => r.id === competingMoveId), { type: 'moveResult', id: competingMoveId, status: 'conflict' });
    // Only c's ordinary move reached Rust after b's commit; replay was rejected before Rust.
    assert.equal(moveCalls.length, moveCallsInFlight + 1);
    assert.equal(opLogCount, opsBefore + 1);
    assert.equal(freeTwo.board_x, 44);
    assert.equal(freeTwo.board_y, 55);
    assert.equal(legacySent.some(m => m.type === 'SPACE_DRAG_EVENT'), false);
    channels.remove(c.peerId);
    await waitFor(() => b.latestTwo().board_x === 44, 'b converged after raceMove');

    // 7. Generation bump clears active drag, drops old subscriptions, re-subscribes cleanly.
    const prevBLooseGrants = b.dragEvents().filter(e => e.status === 'granted' && e.item_id === 'loose-1' && e.peer_id === b.peerId).length;
    assert.equal(b.guest.beginDrag(b.latestLoose()), true);
    await waitFor(() => b.dragEvents().filter(e => e.status === 'granted' && e.item_id === 'loose-1' && e.peer_id === b.peerId).length === prevBLooseGrants + 1, 'gen grant');
    const genToken = b.dragEvents().filter(e => e.status === 'granted' && e.item_id === 'loose-1' && e.peer_id === b.peerId).at(-1)!.token;
    docGeneration = '8';
    docRevision += 1n;
    channels.notifyCatalogChanged(String(docRevision));
    await waitFor(() => obs.guest.activeDrags().length === 0 && b.dragEvents().some(e => e.status === 'released' && e.token === genToken), 'gen released');
    assert.equal(obs.guest.activeDrags().length, 0);
    assert.ok(b.dragEvents().some(e => e.status === 'released' && e.token === genToken));

    // 8. Stale delayed drag_target callback on replaced connection cannot grant or cancel new connection.
    const a2 = await connectGuestPeer('WriterA2', 'member');
    const targetGate = Promise.withResolvers<void>();
    delayNextDragTarget = targetGate;
    a2.sendRaw({ type: 'SPACE_DRAG_BEGIN', item_id: 'loose-1', revision: loose.item_revision });
    await tick();
    channels.remove(a2.peerId);
    targetGate.resolve();
    await tick(); await tick();
    assert.equal(obs.guest.activeDrags().length, 0);

    // 9. Unwired host strips drag_version so legacy/unwired hosts never advertise it.
    let strippedPage: Record<string, unknown> | undefined;
    let unwiredDc: any;
    const unwired = hostCatalogChannels(
      spaceId,
      { offer() {}, sendIce() {} },
      async () => JSON.stringify({
        type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
        cursor_version: 1, drag_version: 1, space_id: spaceId,
        revision: '1', access_generation: '1',
        space: { title: 'Unwired', preferred_view: 'board' }, offset: 0, zones: [], items: [],
      }),
      () => {
        unwiredDc = {
          readyState: 'open', bufferedAmount: 0,
          send(bytes: Uint8Array) { strippedPage = decode(bytes); },
          close() { this.readyState = 'closed'; },
        };
        return {
          sctp: { maxMessageSize: 16384 },
          createDataChannel: () => unwiredDc,
          async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
          async setLocalDescription(d: any) { this.localDescription = d; },
          async setRemoteDescription(d: any) { this.remoteDescription = d; }, close() {},
        } as any;
      },
    );
    t.after(unwired.close);
    unwired.handle({ type: 'ready', iceServers: [] });
    unwired.handle({ type: 'admitted', peerId: 'u', publicKeyB64: 'k' });
    unwired.handle({ type: 'answer', peerId: 'u', sdp: 'v=0' });
    await tick();
    unwiredDc.onopen();
    await unwiredDc.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    assert.ok(strippedPage);
    assert.equal('drag_version' in strippedPage!, false);
  });

test('Windows host drag enforces 32-lease session cap', async t => {
  const spaceId = 'space-cap';
  const peers = new Map<string, any>();
  const cursors = new Map<string, any>();
  let currentId = '';
  const channels = hostCatalogChannels(
    spaceId,
    { offer() {}, sendIce() {} },
    async () => JSON.stringify({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, cursor_version: 1, drag_version: 1,
      space_id: spaceId, revision: '1', access_generation: '1',
      space: { title: 'Cap', preferred_view: 'board' }, offset: 0, zones: [], items: [],
    }),
    () => {
      const id = currentId;
      const dc: any = {
        readyState: 'open', bufferedAmount: 0, sent: [] as Record<string, unknown>[],
        send(bytes: Uint8Array) { this.sent.push(decode(bytes)); },
        close() { this.readyState = 'closed'; },
      };
      peers.set(id, dc);
      return {
        sctp: { maxMessageSize: 16384 },
        createDataChannel: () => dc,
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d: any) { this.localDescription = d; },
        async setRemoteDescription(d: any) { this.remoteDescription = d; }, close() {},
      } as any;
    },
    async () => JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'x', status: 'denied' }),
    undefined, undefined, undefined,
    {
      participants: async req => ({
        ownerId: 'org', ownerName: 'Org', name: req.peerId, role: 'member', generation: '1', expiresAtMs: null,
      }),
    },
    {
      clock: { now: () => 1000, schedule: () => 0 as any, cancel() {} },
      target: async req => ({ allowed: true, generation: '1', expiresAtMs: null, version: req.revision }),
    },
  );
  t.after(channels.close);
  channels.handle({ type: 'ready', iceServers: [] });
  for (let i = 0; i < 33; i++) {
    currentId = `p-${i}`;
    channels.handle({ type: 'admitted', peerId: currentId, publicKeyB64: `k-${i}` });
    channels.handle({ type: 'answer', peerId: currentId, sdp: 'v=0' });
    await tick();
    const dc = peers.get(currentId);
    dc.onopen();
    await dc.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    await dc.onmessage({ data: encode({ type: 'SPACE_DRAG_SUBSCRIBE' }) });
    await dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', item_id: `item-${i}`, revision: '1' }) });
    cursors.set(currentId, dc);
  }
  const lastMsgs = peers.get('p-32').sent.filter((m: any) => m.type === 'SPACE_DRAG_EVENT');
  assert.equal(lastMsgs.at(-1).status, 'denied');
  assert.equal(lastMsgs.at(-1).token, '0');
  assert.equal(peers.get('p-0').sent.filter((m: any) => m.type === 'SPACE_DRAG_EVENT' && m.status === 'granted').length, 32);

  // If delivery to the owner fails, observers must not see a grant after its rollback.
  const owner = peers.get('p-0');
  await owner.onmessage({ data: encode({ type: 'SPACE_DRAG_CANCEL', token: '1' }) });
  owner.send = () => { throw new Error('owner disconnected'); };
  await owner.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', item_id: 'item-0', revision: '1' }) });
  const observed = peers.get('p-32').sent.filter((m: any) => m.item_id === 'item-0');
  assert.deepEqual(observed.map((m: any) => m.status), ['released', 'granted', 'released']);
  assert.equal(observed[1].token, observed[2].token);
});

test('Windows host zone drag: Phase 5.1-5.8 parity with real connectSpaceGuest, legacy subscriber, 100-child zone_delta and races',
  { timeout: 20000 }, async t => {
    const { connectSpaceGuest } = await import('../src/p2p/spaceGuestChannel.ts');
    const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
    const { randomBytes } = await import('node:crypto');
    const { EventEmitter, on } = await import('node:events');
    const { readFileSync } = await import('node:fs');
    const { resolve } = await import('node:path');

    const vectors = JSON.parse(readFileSync(
      resolve(import.meta.dirname, '../../../../fixtures/stage7/space-zone-drag-vectors.json'),
      'utf8',
    ));

    let hostNow = 1000;
    let timerSeq = 0;
    const timers = new Map<number, { fn: () => void; at: number }>();
    const advanceHost = (ms: number) => {
      hostNow += ms;
      for (const [id, job] of [...timers.entries()]) {
        if (job.at <= hostNow) {
          timers.delete(id);
          job.fn();
        }
      }
    };

    const spaceId = 'space-zone-host';
    let docRevision = 9007199254740993n;
    let docGeneration = '7';
    let opLogCount = 0;
    let docReadCount = 0;
    const appliedOpIds = new Set<string>();
    const zoneAuth = new Map<string, string>();
    const zones = new Map<string, {
      zone_id: string; title: string; revision: string;
      board_x: number; board_y: number; board_width: number; board_height: number; board_z_index: number;
    }>([
      ['shared-zone', { zone_id: 'shared-zone', title: 'Shared', revision: '9007199254740993', board_x: 100, board_y: 120, board_width: 500, board_height: 360, board_z_index: 1 }],
      ['other-zone', { zone_id: 'other-zone', title: 'Other', revision: '2', board_x: 900, board_y: 100, board_width: 300, board_height: 220, board_z_index: 2 }],
      ['same-id', { zone_id: 'same-id', title: 'SameIdZone', revision: '3', board_x: 1400, board_y: 100, board_width: 280, board_height: 200, board_z_index: 3 }],
      ['member-zone', { zone_id: 'member-zone', title: 'MemberZone', revision: '1', board_x: 1800, board_y: 100, board_width: 260, board_height: 180, board_z_index: 4 }],
      ['bulk-zone', { zone_id: 'bulk-zone', title: 'BulkZone', revision: '1', board_x: 200, board_y: 800, board_width: 1200, board_height: 900, board_z_index: 5 }],
    ]);
    const items = new Map<string, Record<string, unknown>>([
      ['child-1', { item_id: 'child-1', author_device_id: 'org', kind: 'note', title: 'Child1', zone_id: 'shared-zone', item_revision: '9007199254740995', access_generation: docGeneration, board_x: 120, board_y: 150, board_width: 180, board_height: 90, board_z_index: 10 }],
      ['child-2', { item_id: 'child-2', author_device_id: 'org', kind: 'note', title: 'Child2', zone_id: 'shared-zone', item_revision: '4', access_generation: docGeneration, board_x: 340, board_y: 150, board_width: 180, board_height: 90, board_z_index: 11 }],
      ['loose-1', { item_id: 'loose-1', author_device_id: 'org', kind: 'note', title: 'Loose1', item_revision: '5', access_generation: docGeneration, board_x: 500, board_y: 50, board_width: 180, board_height: 90, board_z_index: 12 }],
      ['loose-2', { item_id: 'loose-2', author_device_id: 'org', kind: 'note', title: 'Loose2', item_revision: '6', access_generation: docGeneration, board_x: 720, board_y: 50, board_width: 180, board_height: 90, board_z_index: 13 }],
      ['same-id', { item_id: 'same-id', author_device_id: 'org', kind: 'note', title: 'SameIdCard', item_revision: '7', access_generation: docGeneration, board_x: 50, board_y: 50, board_width: 160, board_height: 80, board_z_index: 14 }],
    ]);
    for (let i = 0; i < 100; i++) {
      items.set(`bulk-${i}`, {
        item_id: `bulk-${i}`, author_device_id: 'org', kind: 'note', title: `B${i}`, zone_id: 'bulk-zone',
        item_revision: '1', access_generation: docGeneration,
        board_x: 210 + (i % 10) * 100, board_y: 810 + Math.floor(i / 10) * 80,
        board_width: 90, board_height: 70, board_z_index: 100 + i,
      });
    }

    let lastCommittedZoneDelta: { base: string; revision: string; zone_delta: Record<string, unknown> } | undefined;
    const peerMeta = new Map<string, { role: 'member' | 'viewer'; name: string; key: string }>();
    const moveCalls: Array<Record<string, unknown>> = [];
    const zoneCalls: Array<Record<string, unknown>> = [];
    const targetCalls: Array<Record<string, unknown>> = [];
    let missingTargets = false;
    const opTargetCalls: Array<Record<string, unknown>> = [];
    const catalogPageCalls: Array<Record<string, unknown>> = [];
    let delayNextZone: PromiseWithResolvers<void> | undefined;
    let delayNextTarget: PromiseWithResolvers<void> | undefined;
    const hostSideCatalog = new Map<string, { dc: any; pc: any; guestDc?: any }>();
    let pendingCreatedId = '';

    const waitFor = async (pred: () => boolean, label: string) => {
      // Signing runs off-thread. A fixed number of setImmediate turns can expire in milliseconds.
      const deadline = performance.now() + 5000;
      while (performance.now() < deadline) {
        if (pred()) return;
        await new Promise(resolve => setTimeout(resolve, 1));
      }
      assert.fail(`Timed out waiting for: ${label}`);
    };

    const verifySignedOp = async (peerId: string, raw: string) => {
      const meta = peerMeta.get(peerId);
      if (!meta || meta.role !== 'member') return null;
      const op = JSON.parse(raw);
      const baseDigits = (/"base_item_revision":(0|[1-9]\d{0,19})/.exec(raw) ?? [])[1];
      const genDigits = (/"access_generation":(0|[1-9]\d{0,19})/.exec(raw) ?? [])[1];
      if (!baseDigits || !genDigits) return null;
      const key = await crypto.subtle.importKey('raw', Buffer.from(meta.key, 'base64url'),
        { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
      const canonical = await canonicalOperationBytes({
        ...op, base_item_revision: baseDigits, access_generation: genDigits,
      });
      const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key,
        Buffer.from(op.signature_b64, 'base64url'), canonical);
      return ok && op.author_device_id === peerId ? { op, baseDigits, genDigits } : null;
    };

    const resolveOpTargets = (raw: string): DragTarget[] => {
      const op = JSON.parse(raw);
      const parentOf = (id: string) => {
        const row = items.get(id);
        return row && !row.deleted && typeof row.zone_id === 'string' ? row.zone_id : '';
      };
      const out: DragTarget[] = [];
      let p: Record<string, unknown> = {};
      try { p = JSON.parse(op.payload_json ?? '{}'); } catch {}
      if (['create_zone', 'rename_zone', 'move_zone', 'dissolve_zone'].includes(op.action)) {
        if (typeof p.zone_id === 'string') out.push({ kind: 'zone', id: p.zone_id, parent: '' });
      } else if (op.action === 'put_item_in_zone') {
        if (typeof op.target_item_id === 'string') out.push({ kind: 'card', id: op.target_item_id, parent: parentOf(op.target_item_id) });
        if (typeof p.target_zone_id === 'string') out.push({ kind: 'zone', id: p.target_zone_id, parent: '' });
      } else if (op.action === 'transfer_item_zone') {
        if (typeof op.target_item_id === 'string') out.push({ kind: 'card', id: op.target_item_id, parent: parentOf(op.target_item_id) });
        if (typeof p.source_zone_id === 'string') out.push({ kind: 'zone', id: p.source_zone_id, parent: '' });
        if (typeof p.target_zone_id === 'string') out.push({ kind: 'zone', id: p.target_zone_id, parent: '' });
      } else if (op.action === 'extract_item_from_zone') {
        if (typeof op.target_item_id === 'string') out.push({ kind: 'card', id: op.target_item_id, parent: parentOf(op.target_item_id) });
        if (typeof p.source_zone_id === 'string') out.push({ kind: 'zone', id: p.source_zone_id, parent: '' });
      } else if (op.action === 'move_canvas_item') {
        if (typeof op.target_item_id === 'string') {
          const ap = parentOf(op.target_item_id);
          out.push({ kind: 'card', id: op.target_item_id, parent: ap });
          const ep = typeof p.expected_zone_id === 'string' ? p.expected_zone_id : '';
          if (ep !== ap) out.push({ kind: 'card', id: op.target_item_id, parent: ep });
        }
      } else if (typeof op.target_item_id === 'string') {
        out.push({ kind: 'card', id: op.target_item_id, parent: parentOf(op.target_item_id) });
      }
      return out;
    };

    const channels = hostCatalogChannels(
      spaceId,
      { offer() {}, sendIce() {} },
      async req => {
        catalogPageCalls.push(req);
        docReadCount++;
        const allItems = [...items.values()].map(it => ({ ...it, access_generation: docGeneration }));
        if (req.catalogVersion === 2) {
          return JSON.stringify({
            type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
            zone_commands_version: 1, cursor_version: 1, drag_version: 1, zone_drag_version: 1,
            space_id: spaceId, revision: String(docRevision), access_generation: docGeneration,
            space: { title: 'ZoneHost', preferred_view: 'board' }, offset: 0,
            zones: [...zones.values()], items: allItems,
          });
        }
        return JSON.stringify({
          type: 'SPACE_CATALOG_SNAPSHOT', revision: String(docRevision),
          space: { title: 'ZoneHost', preferred_view: 'board' }, offset: 0,
          items: allItems.map(({ item_id }) => ({ item_id })),
        });
      },
      () => {
        const id = pendingCreatedId;
        const dc: any = {
          readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
          onopen: null, onclose: null, onerror: null, onmessage: null,
          send(bytes: Uint8Array) {
            const wire = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
            hostSideCatalog.get(id)?.guestDc?.onmessage?.({ data: wire });
          },
          close() { this.readyState = 'closed'; },
        };
        const pc: any = {
          sctp: { maxMessageSize: 65536 },
          closed: false,
          ondatachannel: null,
          createDataChannel(label: string) {
            assert.equal(label, 'downdone-space-v1');
            return dc;
          },
          async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
          async setLocalDescription(d: any) { this.localDescription = d; },
          async setRemoteDescription(d: any) { this.remoteDescription = d; },
          async addIceCandidate() {},
          close() { this.closed = true; },
        };
        hostSideCatalog.set(id, { dc, pc });
        return pc;
      },
      async req => {
        moveCalls.push(req);
        const verified = await verifySignedOp(req.peerId, req.operationJson);
        if (!verified) return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: JSON.parse(req.operationJson).op_id, status: 'denied' });
        const { op, baseDigits, genDigits } = verified;
        if (appliedOpIds.has(op.op_id)) return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'duplicate' });
        if (genDigits !== docGeneration) return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'denied' });
        const row = items.get(op.target_item_id);
        if (!row || row.zone_id != null) return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'denied' });
        if (baseDigits !== row.item_revision) return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'conflict' });
        const bp = JSON.parse(op.payload_json).board_position;
        row.board_x = bp.x;
        row.board_y = bp.y;
        row.item_revision = String(BigInt(baseDigits) + 1n);
        docRevision += 1n;
        opLogCount += 1;
        appliedOpIds.add(op.op_id);
        lastCommittedZoneDelta = undefined;
        return JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: op.op_id, status: 'applied', revision: String(docRevision) });
      },
      undefined,
      async req => {
        zoneCalls.push(req);
        if (delayNextZone) {
          const gate = delayNextZone;
          delayNextZone = undefined;
          await gate.promise;
        }
        const verified = await verifySignedOp(req.peerId, req.operationJson);
        if (!verified) return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: JSON.parse(req.operationJson).op_id, status: 'denied' });
        const { op, baseDigits, genDigits } = verified;
        if (appliedOpIds.has(op.op_id)) {
          return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'duplicate', revision: String(docRevision) });
        }
        if (genDigits !== docGeneration) return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
        const p = JSON.parse(op.payload_json);
        if (op.action === 'move_zone') {
          const z = zones.get(p.zone_id);
          const baseZ = (/"base_zone_revision":(0|[1-9]\d{0,19})/.exec(op.payload_json) ?? [])[1];
          if (!z) return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
          if (baseZ !== z.revision) return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'conflict', revision: String(docRevision) });
          const dx = p.world_origin.x - z.board_x;
          const dy = p.world_origin.y - z.board_y;
          const oldRev = String(docRevision);
          z.board_x = p.world_origin.x;
          z.board_y = p.world_origin.y;
          z.revision = String(BigInt(z.revision) + 1n);
          const deltaItems: Array<{ item_id: string; board_x: number; board_y: number }> = [];
          for (const it of items.values()) {
            if (it.zone_id === z.zone_id) {
              it.board_x = (it.board_x as number) + dx;
              it.board_y = (it.board_y as number) + dy;
              deltaItems.push({ item_id: String(it.item_id), board_x: it.board_x as number, board_y: it.board_y as number });
            }
          }
          docRevision += 1n;
          opLogCount += 1;
          appliedOpIds.add(op.op_id);
          lastCommittedZoneDelta = {
            base: oldRev,
            revision: String(docRevision),
            zone_delta: {
              version: 1, kind: 'move_zone', access_generation: docGeneration, zone_id: z.zone_id,
              base_zone_revision: baseZ, zone_revision: z.revision,
              board_x: z.board_x, board_y: z.board_y, items: deltaItems,
            },
          };
          return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(docRevision) });
        }
        if (op.action === 'move_canvas_item') {
          const it = items.get(op.target_item_id);
          if (!it || it.zone_id !== (p.expected_zone_id ?? null)) {
            return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
          }
          const z = p.expected_zone_id ? zones.get(p.expected_zone_id) : undefined;
          const baseZ = p.expected_zone_id ? (/"base_zone_revision":(0|[1-9]\d{0,19})/.exec(op.payload_json) ?? [])[1] : undefined;
          if (baseDigits !== it.item_revision || (z && baseZ !== z.revision)) {
            return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'conflict', revision: String(docRevision) });
          }
          it.board_x = p.target_world_origin.x;
          it.board_y = p.target_world_origin.y;
          it.item_revision = String(BigInt(baseDigits) + 1n);
          if (z) z.revision = String(BigInt(z.revision) + 1n);
          docRevision += 1n;
          opLogCount += 1;
          appliedOpIds.add(op.op_id);
          lastCommittedZoneDelta = undefined;
          return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(docRevision) });
        }
        if (op.action === 'dissolve_zone') {
          const z = zones.get(p.zone_id);
          if (!z || (zoneAuth.get(z.zone_id) && zoneAuth.get(z.zone_id) !== req.peerId)) {
            return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
          }
          zones.delete(p.zone_id);
          docRevision += 1n;
          opLogCount += 1;
          appliedOpIds.add(op.op_id);
          lastCommittedZoneDelta = undefined;
          return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(docRevision) });
        }
        if (op.action === 'rename_zone') {
          const z = zones.get(p.zone_id);
          if (!z) return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
          z.title = p.title;
          z.revision = String(BigInt(z.revision) + 1n);
          docRevision += 1n;
          opLogCount += 1;
          appliedOpIds.add(op.op_id);
          lastCommittedZoneDelta = undefined;
          return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(docRevision) });
        }
        return JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied' });
      },
      async req => {
        if (lastCommittedZoneDelta && lastCommittedZoneDelta.base === req.baseRevision) {
          return JSON.stringify({
            type: 'SPACE_CATALOG_CHANGED',
            base: lastCommittedZoneDelta.base,
            revision: lastCommittedZoneDelta.revision,
            zone_delta: lastCommittedZoneDelta.zone_delta,
          });
        }
        return JSON.stringify({ type: 'SPACE_CATALOG_CHANGED', revision: String(docRevision) });
      },
      {
        async participants(req) {
          const meta = peerMeta.get(req.peerId)!;
          return { ownerId: 'org', ownerName: 'Owner', name: meta.name, role: meta.role, generation: docGeneration, expiresAtMs: null };
        },
      },
      {
        clock: {
          now: () => hostNow,
          schedule: (fn, ms) => {
            const id = ++timerSeq;
            timers.set(id, { fn, at: hostNow + ms });
            return id as unknown as ReturnType<typeof setTimeout>;
          },
          cancel: id => { timers.delete(id as unknown as number); },
        },
        async target(req) {
          targetCalls.push(req);
          if (delayNextTarget) {
            const gate = delayNextTarget;
            delayNextTarget = undefined;
            await gate.promise;
          }
          const meta = peerMeta.get(req.peerId);
          if (!meta || meta.role !== 'member' || meta.key !== req.peerKey) {
            return { allowed: false, generation: docGeneration, expiresAtMs: null, version: '' };
          }
          const kind = req.targetKind ?? 'card';
          const id = req.targetId ?? req.itemId ?? '';
          if (kind === 'zone') {
            const z = zones.get(id);
            const ok = Boolean(z && z.revision === req.revision && !req.zoneId);
            return { allowed: ok, generation: docGeneration, expiresAtMs: null, targetKind: 'zone', targetId: id, zoneId: null, version: ok ? z!.revision : '' };
          }
          const it = items.get(id);
          if (!it || it.deleted) return { allowed: false, generation: docGeneration, expiresAtMs: null, targetKind: 'card', targetId: id, zoneId: req.zoneId ?? null, version: '' };
          if (req.zoneId) {
            const z = zones.get(req.zoneId);
            const ok = Boolean(z && it.zone_id === req.zoneId && it.item_revision === req.revision && z.revision === req.zoneRevision);
            return { allowed: ok, generation: docGeneration, expiresAtMs: null, targetKind: 'card', targetId: id, zoneId: req.zoneId, version: ok ? `${it.item_revision}:${z!.revision}` : '' };
          }
          const ok = it.zone_id == null && it.item_revision === req.revision;
          return { allowed: ok, generation: docGeneration, expiresAtMs: null, targetKind: 'card', targetId: id, zoneId: null, version: ok ? String(it.item_revision) : '' };
        },
        async operationTargets(req) {
          opTargetCalls.push(req);
          return { generation: docGeneration, expiresAtMs: null, targets: missingTargets ? [] : resolveOpTargets(req.operationJson) };
        },
      },
    );
    t.after(channels.close);
    channels.handle({ type: 'ready', iceServers: [] });

    const connectGuestPeer = async (name: string, role: 'member' | 'viewer') => {
      const events: GuestChannelEvent[] = [];
      const bus = new EventEmitter();
      const outgoing = on(bus, 'join');
      const socket = { send: (raw: string) => bus.emit('join', JSON.parse(raw)), close() {} };
      const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void })
        .onmessage({ data: JSON.stringify(msg) });
      let guestCursor: any;
      let hostCursor: any;
      let guestClock = 1000;
      let dropNextPreview = false;
      let reorderHold: ArrayBuffer | undefined;
      let reorderNext = false;
      let peerId = '';
      let publicKeyB64 = '';
      let hostDc: any;
      let hostPc: any;
      let syncRequests = 0;
      let snapshotPages = 0;
      let zoneDeltas = 0;
      const rawZoneResults: Record<string, unknown>[] = [];
      const rawMoveResults: Record<string, unknown>[] = [];
      const rawFrames: Record<string, unknown>[] = [];

      const guestDc: any = {
        label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
        readyState: 'open', binaryType: 'arraybuffer',
        onopen: null, onclose: null, onerror: null, onmessage: null,
        send(bytes: Uint8Array) {
          const msg = decode(bytes);
          if (msg.type === 'SPACE_SYNC_REQUEST') syncRequests++;
          const copy = new Uint8Array(bytes);
          void hostDc.onmessage({ data: copy.buffer });
        },
        close() { this.readyState = 'closed'; },
      };
      const guestPc: any = {
        sctp: { maxMessageSize: 65536 },
        ondatachannel: null,
        close() { this.closed = true; },
        createDataChannel(label: string, config: RTCDataChannelInit) {
          assert.equal(label, 'downdone-space-cursor-v1');
          assert.deepEqual(config, { ordered: false, maxRetransmits: 0 });
          guestCursor = {
            readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
            onmessage: null, onclose: null, onerror: null,
            send(bytes: Uint8Array) {
              if (dropNextPreview) {
                dropNextPreview = false;
                return;
              }
              const copy = new Uint8Array(bytes);
              if (reorderNext) {
                reorderNext = false;
                reorderHold = copy.buffer;
                return;
              }
              hostCursor?.onmessage?.({ data: copy.buffer });
              if (reorderHold) {
                const delayed = reorderHold;
                reorderHold = undefined;
                hostCursor?.onmessage?.({ data: delayed });
              }
            },
            close() { this.readyState = 'closed'; hostCursor?.onclose?.(); },
          };
          hostCursor = {
            label: 'downdone-space-cursor-v1', ordered: false, maxRetransmits: 0, maxPacketLifeTime: null,
            readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
            onmessage: null, onclose: null, onerror: null,
            send(bytes: Uint8Array) {
              const copy = new Uint8Array(bytes);
              guestCursor?.onmessage?.({ data: copy.buffer });
            },
            close() { this.readyState = 'closed'; },
          };
          hostPc.ondatachannel({ channel: hostCursor });
          return guestCursor;
        },
      };

      const guest = connectSpaceGuest(
        `https://dd.denbych.com/space/${spaceId}?i=test#${randomBytes(32).toString('base64url')}`,
        name, '0023', e => events.push(e),
        () => guestPc as unknown as RTCPeerConnection,
        () => socket as unknown as WebSocket,
        { dragClock: { now: () => guestClock } },
      );
      t.after(guest.close);
      incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
      const req = (await outgoing.next()).value[0];
      peerId = req.deviceId;
      publicKeyB64 = req.publicKeyB64;
      peerMeta.set(peerId, { role, name, key: publicKeyB64 });
      pendingCreatedId = peerId;
      channels.handle({ type: 'admitted', peerId, publicKeyB64 });
      channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
      await tick();
      const entry = hostSideCatalog.get(peerId)!;
      hostDc = entry.dc;
      hostPc = entry.pc;
      const origGuestDc = guestDc;
      const wrapGuestDc = {
        onmessage: (ev: { data: ArrayBuffer }) => {
          const msg = decode(ev.data);
          rawFrames.push(msg);
          if (msg.type === 'SPACE_CATALOG_SNAPSHOT') snapshotPages++;
          if (msg.type === 'SPACE_CATALOG_CHANGED' && msg.zone_delta) zoneDeltas++;
          if (msg.type === 'SPACE_ZONE_RESULT') rawZoneResults.push(msg);
          if (msg.type === 'SPACE_MOVE_RESULT') rawMoveResults.push(msg);
          origGuestDc.onmessage?.(ev);
        },
      };
      entry.guestDc = wrapGuestDc;
      hostDc.onopen();
      incoming({ type: 'SPACE_JOIN_PENDING', peerId, iceServers: [] });
      incoming({ type: 'SPACE_ADMITTED', peerId, role, organizerDeviceId: 'org', organizerPublicKeyB64: 'org-key' });
      guestPc.ondatachannel({ channel: guestDc });
      await waitFor(() => events.some(e => e.type === 'catalog') && guest.zoneDragSubscribed(), `${name} ready`);
      const catalog = () => events.filter((e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog').at(-1)!.catalog;
      const dragEvents = () => events.filter((e): e is Extract<GuestChannelEvent, { type: 'drag' }> => e.type === 'drag').map(e => e.drag);
      return {
        guest, events, catalog, dragEvents, peerId, hostDc, guestDc, rawZoneResults, rawMoveResults, rawFrames,
        stats: () => ({ syncRequests, snapshotPages, zoneDeltas }),
        dropNextPreview: () => { dropNextPreview = true; },
        reorderNextPreview: () => { reorderNext = true; },
        advanceClock: (ms: number) => { guestClock += ms; },
        sendRaw: (msg: unknown) => hostDc.onmessage({ data: encode(msg) }),
        sendRawPreview: (msg: unknown) => hostCursor?.onmessage?.({ data: encode(msg) }),
        zone: (id: string) => catalog().zones.find(z => z.zone_id === id)!,
        item: (id: string) => catalog().items.find(i => i.item_id === id)!,
      };
    };

    const a = await connectGuestPeer('ZDragA', 'member');
    const b = await connectGuestPeer('ZDragB', 'member');
    const obs = await connectGuestPeer('ZObserver', 'viewer');
    const viewer = await connectGuestPeer('ZViewer', 'viewer');
    zoneAuth.set('member-zone', b.peerId);

    // Connect legacy v2 subscriber (uses {"type":"SPACE_DRAG_SUBSCRIBE"} without zone_drag_version).
    pendingCreatedId = 'z-legacy';
    peerMeta.set('z-legacy', { role: 'member', name: 'ZLegacy', key: 'k-z-legacy' });
    channels.handle({ type: 'admitted', peerId: 'z-legacy', publicKeyB64: 'k-z-legacy' });
    channels.handle({ type: 'answer', peerId: 'z-legacy', sdp: 'v=0' });
    await tick();
    const legEntry = hostSideCatalog.get('z-legacy')!;
    const legMsgs: Record<string, unknown>[] = [];
    const legPreviews: Record<string, unknown>[] = [];
    legEntry.guestDc = { onmessage: ({ data }: { data: ArrayBuffer }) => legMsgs.push(decode(data)) };
    const legCursor = {
      label: 'downdone-space-cursor-v1', ordered: false, maxRetransmits: 0, maxPacketLifeTime: null,
      readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
      onmessage: null, onclose: null, onerror: null,
      send(bytes: Uint8Array) { legPreviews.push(decode(bytes)); },
      close() { this.readyState = 'closed'; },
    };
    legEntry.dc.onopen();
    await legEntry.dc.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    legEntry.pc.ondatachannel({ channel: legCursor });
    await tick();
    await legEntry.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_SUBSCRIBE' }) });
    // Legacy cannot begin extended zone drag.
    await legEntry.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'shared-zone', revision: '9007199254740993' }) });
    assert.equal(legMsgs.some(m => m.type === 'SPACE_DRAG_EVENT'), false);

    // Phase 5.1: Zone drag blocks child grab, untokenized zone commands (incl. owner dissolve), and untokenized SPACE_MOVE,
    // while NOT blocking independent other-zone or loose-2.
    assert.equal(a.guest.beginZoneDrag(a.zone('member-zone')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_id === 'member-zone'), 'member-zone grant');
    const mZoneTok = obs.dragEvents().find(e => e.status === 'granted' && e.target_id === 'member-zone')!.token;
    // An unresolved native lookup must not allow a write through an active lease.
    missingTargets = true;
    const callsBeforeLookup = zoneCalls.length;
    const unresolved = await b.guest.sendZoneCommand({ action: 'dissolve_zone', zone_id: 'member-zone' });
    missingTargets = false;
    assert.equal(zoneCalls.length, callsBeforeLookup);
    assert.equal(unresolved.status, 'denied');
    const dissolveRes = await b.guest.sendZoneCommand({ action: 'dissolve_zone', zone_id: 'member-zone' });
    assert.equal(dissolveRes.status, 'denied');
    assert.equal(zones.has('member-zone'), true);
    assert.equal(a.guest.cancelDrag(mZoneTok), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'released' && e.token === mZoneTok), 'member-zone release');

    assert.equal(a.guest.beginZoneDrag(a.zone('shared-zone')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_id === 'shared-zone'), 'shared-zone grant');
    const zTok1 = obs.dragEvents().find(e => e.status === 'granted' && e.target_id === 'shared-zone')!.token;
    assert.equal(b.guest.beginDrag(b.item('child-1')), true);
    await waitFor(() => b.dragEvents().some(e => e.status === 'denied' && e.target_id === 'child-1'), 'child-1 denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'move_zone', zone_id: 'shared-zone', world_origin: { x: 200, y: 200 } })).status, 'denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'move_canvas_item', item_id: 'child-1', target_world_origin: { x: 200, y: 200 } })).status, 'denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'rename_zone', zone_id: 'shared-zone', title: 'Blocked' })).status, 'denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'put_item_in_zone', item_id: 'loose-1', target_zone_id: 'shared-zone' })).status, 'denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'extract_item_from_zone', item_id: 'child-1', source_zone_id: 'shared-zone' })).status, 'denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'transfer_item_zone', item_id: 'child-1', source_zone_id: 'shared-zone', target_zone_id: 'other-zone' })).status, 'denied');
    // Viewer raw begin denied only to viewer.
    viewer.sendRaw({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'other-zone', revision: '2' });
    await waitFor(() => viewer.dragEvents().some(e => e.status === 'denied' && e.target_id === 'other-zone'), 'viewer denied');
    // Independent target (other-zone) is NOT blocked while shared-zone is dragged.
    assert.equal(b.guest.beginZoneDrag(b.zone('other-zone')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_id === 'other-zone'), 'other-zone independent grant');
    const otherTok = obs.dragEvents().find(e => e.status === 'granted' && e.target_id === 'other-zone')!.token;
    b.guest.cancelDrag(otherTok);
    a.guest.cancelDrag(zTok1);
    await waitFor(() => obs.guest.activeDrags().length === 0, 'Phase 5.1 cleared');
    assert.equal(opLogCount, 0);

    // Phase 5.2: Child drag blocks parent zone grab & untokenized bypasses.
    assert.equal(a.guest.beginDrag(a.item('child-1')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_id === 'child-1'), 'child-1 grant');
    const cTok1 = obs.dragEvents().find(e => e.status === 'granted' && e.target_id === 'child-1')!.token;
    assert.equal(b.guest.beginZoneDrag(b.zone('shared-zone')), true);
    await waitFor(() => b.dragEvents().some(e => e.status === 'denied' && e.target_id === 'shared-zone'), 'shared-zone denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'move_zone', zone_id: 'shared-zone', world_origin: { x: 250, y: 250 } })).status, 'denied');
    assert.equal((await b.guest.sendZoneCommand({ action: 'extract_item_from_zone', item_id: 'child-1', source_zone_id: 'shared-zone' })).status, 'denied');
    a.guest.cancelDrag(cTok1);
    await waitFor(() => obs.guest.activeDrags().length === 0, 'Phase 5.2 cleared');

    // Phase 5.3: Same-ID namespace separation; legacy sees only free card.
    assert.equal(a.guest.beginDrag(a.item('same-id')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_kind === 'card' && e.target_id === 'same-id'), 'same-id card grant');
    const sameCardTok = obs.dragEvents().find(e => e.status === 'granted' && e.target_kind === 'card' && e.target_id === 'same-id')!.token;
    assert.equal(b.guest.beginZoneDrag(b.zone('same-id')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_kind === 'zone' && e.target_id === 'same-id'), 'same-id zone grant');
    const sameZoneTok = obs.dragEvents().find(e => e.status === 'granted' && e.target_kind === 'zone' && e.target_id === 'same-id')!.token;
    assert.notEqual(sameCardTok, sameZoneTok);
    assert.equal(legMsgs.some(m => m.type === 'SPACE_DRAG_EVENT' && m.item_id === 'same-id' && m.token === sameCardTok), true);
    assert.equal(legMsgs.some(m => m.target_kind === 'zone'), false);
    a.guest.cancelDrag(sameCardTok);
    b.guest.cancelDrag(sameZoneTok);
    await waitFor(() => obs.guest.activeDrags().length === 0, 'Phase 5.3 cleared');

    // Phase 5.4: Two children of same zone drag & preview independently; first commits (bumping parent rev > 2^53);
    // second with stale parent rev gets released -> conflict -> rollback -> resync -> commit.
    assert.equal(a.guest.beginDrag(a.item('child-1')), true);
    assert.equal(b.guest.beginDrag(b.item('child-2')), true);
    await waitFor(() => obs.guest.activeDrags().length === 2, 'two siblings granted');
    const sibTokA = obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'child-1').at(-1)!.token;
    const sibTokB = obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'child-2').at(-1)!.token;
    const docsBeforePreview = docReadCount;
    assert.equal(a.guest.previewDrag(sibTokA, 145.5, 160.25), true);
    assert.equal(b.guest.previewDrag(sibTokB, 355.75, 180.5), true);
    assert.deepEqual([obs.guest.dragPosition('child-1')?.x, obs.guest.dragPosition('child-1')?.y], [145.5, 160.25]);
    assert.deepEqual([obs.guest.dragPosition('child-2')?.x, obs.guest.dragPosition('child-2')?.y], [355.75, 180.5]);
    assert.equal(docReadCount, docsBeforePreview, 'previews never read document');
    assert.equal(opLogCount, 0);

    const bChild2Stale = b.item('child-2');
    const bSharedStale = b.zone('shared-zone');
    const c1Finish = await a.guest.finishItemDrag(a.item('child-1'), 145.5, 160.25, sibTokA, a.zone('shared-zone'));
    assert.equal(c1Finish.status, 'applied');
    assert.equal(zones.get('shared-zone')!.revision, '9007199254740994');
    assert.equal(items.get('child-1')!.item_revision, '9007199254740996');
    // Verify B can still attempt finish with stale parent rev via raw frame -> released before conflict.
    const c2RawOrder: string[] = [];
    const origBOn = b.guestDc.onmessage;
    b.guestDc.onmessage = (ev: { data: ArrayBuffer }) => {
      const m = decode(ev.data);
      if (m.type === 'SPACE_DRAG_EVENT' && m.status === 'released' && m.token === sibTokB) c2RawOrder.push('released');
      if (m.type === 'SPACE_ZONE_RESULT' && m.id === 'op-sib2-stale') c2RawOrder.push(`result:${m.status}`);
      origBOn?.(ev);
    };
    const { signZoneCommand } = await import('../src/p2p/spaceGuest.ts');
    void signZoneCommand;
    const staleBuilt = await b.guest.finishItemDrag(bChild2Stale, 355.75, 180.5, sibTokB, bSharedStale).catch(() => null);
    if (staleBuilt === null) {
      // Guest refreshed to new parent rev already; send raw stale-version check to verify host releases and denies.
      b.sendRaw({
        type: 'SPACE_ZONE_COMMAND',
        drag_token: sibTokB,
        operation: JSON.stringify({
          op_id: 'op-sib2-stale', space_id: spaceId, author_device_id: b.peerId,
          action: 'move_canvas_item', target_item_id: 'child-2',
          base_item_revision: 4, access_generation: 7,
          payload_json: JSON.stringify({ expected_zone_id: 'shared-zone', base_zone_revision: 9007199254740993, target_world_origin: { x: 355.75, y: 180.5 } }),
        }),
      });
      await waitFor(() => c2RawOrder.length >= 2, 'sib2 stale release + result');
      assert.deepEqual(c2RawOrder.slice(0, 2), ['released', 'result:denied']);
    } else {
      assert.equal(staleBuilt.status, 'conflict');
    }
    b.guestDc.onmessage = origBOn;
    assert.equal(obs.guest.dragPosition('child-2')?.x, 340, 'observer rolled back child-2');

    // Phase 5.5: Preview loss, reorder, 50ms limit, ±1e7, TTL expiry, token abuse, successful zone finish + replay denial.
    await waitFor(() => obs.guest.activeDrags().length === 0, 'pre-5.5 clear');
    assert.equal(a.guest.beginZoneDrag(a.zone('shared-zone')), true);
    await waitFor(() => obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'shared-zone').length >= 2, '5.5 zone grant');
    const oldZTok = obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'shared-zone').at(-1)!.token;
    const readsBefore55 = docReadCount;
    assert.equal(a.guest.previewDrag(oldZTok, 220.25, 140.5), true);
    assert.equal(a.guest.previewDrag(oldZTok, 1, 2), false); // guest 50ms throttle
    a.advanceClock(60);
    a.dropNextPreview();
    assert.equal(a.guest.previewDrag(oldZTok, 250, 150), true); // lost
    a.advanceClock(60);
    a.reorderNextPreview();
    assert.equal(a.guest.previewDrag(oldZTok, 260, 160), true); // held (seq 3)
    a.advanceClock(60);
    advanceHost(60);
    assert.equal(a.guest.previewDrag(oldZTok, 280, 180), true); // sent first (seq 4), then seq 3 arrives
    assert.deepEqual([obs.guest.zoneDragPosition('shared-zone')?.x, obs.guest.zoneDragPosition('shared-zone')?.y], [280, 180]);
    assert.equal(obs.guest.dragPosition('child-1')?.x, 280 + (145.5 - 100));
    assert.equal(docReadCount, readsBefore55, 'zone preview never reads doc');
    assert.equal(legPreviews.length, 0, 'legacy subscriber receives zero extended previews');

    // Out-of-range coordinate ignored
    a.sendRawPreview({ type: 'SPACE_DRAG_PREVIEW', token: oldZTok, seq: '99', x: '10000001', y: '0' });
    assert.equal(obs.guest.zoneDragPosition('shared-zone')?.x, 280);

    // TTL 2000ms expiry
    advanceHost(1999);
    assert.equal(obs.guest.activeDrags().length, 1);
    advanceHost(1);
    assert.equal(obs.guest.activeDrags().length, 0);
    assert.equal(obs.guest.zoneDragPosition('shared-zone')?.x, 100);

    // Token abuse: late, foreign, target substitution, action substitution, invalid token.
    assert.equal(b.guest.beginZoneDrag(b.zone('shared-zone')), true);
    await waitFor(() => obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'shared-zone' && e.peer_id === b.peerId).length === 1, '5.5 B grant');
    const newZTok = obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'shared-zone' && e.peer_id === b.peerId).at(-1)!.token;
    const opsBeforeAbuse = opLogCount;
    assert.equal((await a.guest.finishZoneDrag(a.zone('shared-zone'), 999, 999, oldZTok)).status, 'denied');
    assert.equal((await a.guest.finishZoneDrag(a.zone('shared-zone'), 999, 999, newZTok)).status, 'denied');
    // Invalid token vectors from fixture
    for (const v of vectors.zone_command_envelopes.filter((e: any) => !e.dragTokenValid)) {
      b.sendRaw({ type: 'SPACE_ZONE_COMMAND', drag_token: v.envelope.drag_token, operation: JSON.stringify({ op_id: `op-bad-${Math.random()}` }) });
    }
    await tick();
    // Action substitution (rename_zone with active drag_token) releases & denies.
    b.sendRaw({
      type: 'SPACE_ZONE_COMMAND', drag_token: newZTok,
      operation: JSON.stringify({ op_id: 'op-subst-act', space_id: spaceId, author_device_id: b.peerId, action: 'rename_zone', base_item_revision: 9007199254740994, access_generation: 7, payload_json: JSON.stringify({ zone_id: 'shared-zone', base_zone_revision: 9007199254740994, title: 'Bad' }) }),
    });
    await waitFor(() => obs.guest.activeDrags().length === 0, 'action substitution released');
    assert.equal(opLogCount, opsBeforeAbuse);

    // Phase 5.6: 100-child bulk-zone -> 1 preview derives all 100, 1 write, 1 zone_delta, 0 extra sync/pages.
    const preStatsB = b.stats();
    const preStatsObs = obs.stats();
    assert.equal(b.guest.beginZoneDrag(b.zone('bulk-zone')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_id === 'bulk-zone'), 'bulk grant');
    const bulkTok = obs.dragEvents().find(e => e.status === 'granted' && e.target_id === 'bulk-zone')!.token;
    assert.equal(b.guest.previewDrag(bulkTok, -40.25, 755.5), true);
    for (let i = 0; i < 100; i++) {
      const origX = 210 + (i % 10) * 100;
      const origY = 810 + Math.floor(i / 10) * 80;
      assert.equal(obs.guest.dragPosition(`bulk-${i}`)?.x, -40.25 + (origX - 200));
      assert.equal(obs.guest.dragPosition(`bulk-${i}`)?.y, 755.5 + (origY - 800));
    }
    const opsBeforeBulk = opLogCount;
    const bulkRes = await b.guest.finishZoneDrag(b.zone('bulk-zone'), -40.25, 755.5, bulkTok);
    assert.equal(bulkRes.status, 'applied');
    assert.equal(bulkRes.synced, true);
    await waitFor(() => obs.zone('bulk-zone').board_x === -40.25, 'obs bulk converged');
    assert.equal(opLogCount, opsBeforeBulk + 1);
    assert.equal(b.stats().zoneDeltas - preStatsB.zoneDeltas, 1);
    assert.equal(obs.stats().zoneDeltas - preStatsObs.zoneDeltas, 1);
    assert.equal(b.stats().syncRequests - preStatsB.syncRequests, 0);
    assert.equal(obs.stats().syncRequests - preStatsObs.syncRequests, 0);
    assert.equal(b.stats().snapshotPages - preStatsB.snapshotPages, 0);
    assert.equal(obs.stats().snapshotPages - preStatsObs.snapshotPages, 0);

    // Phase 5.7: Downgrade via legacy subscribe immediately releases active zone lease;
    // delayed Rust zone write serializes competing BEGIN, bypass, and exact replay with released before ACK.
    assert.equal(a.guest.beginZoneDrag(a.zone('other-zone')), true);
    await waitFor(() => obs.dragEvents().some(e => e.status === 'granted' && e.target_id === 'other-zone' && e.peer_id === a.peerId), 'downgrade grant');
    const dgTok = obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'other-zone').at(-1)!.token;
    a.sendRaw({ type: 'SPACE_DRAG_SUBSCRIBE' }); // downgrade to legacy
    await waitFor(() => obs.dragEvents().some(e => e.status === 'released' && e.token === dgTok), 'downgrade released');
    // Re-upgrade A for delayed-write race check
    a.sendRaw({ type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: 1 });
    await tick();

    assert.equal(b.guest.beginZoneDrag(b.zone('other-zone')), true);
    await waitFor(() => obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'other-zone' && e.peer_id === b.peerId).length >= 2, 'race zone grant');
    const raceTok = obs.dragEvents().filter(e => e.status === 'granted' && e.target_id === 'other-zone' && e.peer_id === b.peerId).at(-1)!.token;
    const opsBeforeRace = opLogCount;
    const zoneCallsInFlight = zoneCalls.length;
    const gate = Promise.withResolvers<void>();
    delayNextZone = gate;
    let capturedRaceFrame: Uint8Array | undefined;
    const origBSend = b.guestDc.send.bind(b.guestDc);
    b.guestDc.send = (bytes: Uint8Array) => {
      const m = decode(bytes);
      if (m.type === 'SPACE_ZONE_COMMAND' && m.drag_token === raceTok) capturedRaceFrame = bytes.slice();
      origBSend(bytes);
    };
    const racePromise = b.guest.finishZoneDrag(b.zone('other-zone'), 950.5, 140.25, raceTok);
    await waitFor(() => Boolean(capturedRaceFrame) && obs.dragEvents().some(e => e.status === 'released' && e.token === raceTok), 'capturedRaceFrame + released before ACK');
    b.guestDc.send = origBSend;
    assert.ok(capturedRaceFrame);
    assert.equal(obs.dragEvents().some(e => e.status === 'released' && e.token === raceTok), true, 'released before ACK');
    assert.equal(opLogCount, opsBeforeRace);
    a.sendRaw({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'other-zone', revision: '2' });
    const replayBuf = capturedRaceFrame.buffer.slice(capturedRaceFrame.byteOffset, capturedRaceFrame.byteOffset + capturedRaceFrame.byteLength);
    void b.hostDc.onmessage({ data: replayBuf });
    await tick();
    assert.equal(zoneCalls.length, zoneCallsInFlight + 1, 'replay blocked while write held');
    gate.resolve();
    const raceRes = await racePromise;
    assert.equal(raceRes.status, 'applied');
    await waitFor(() => b.rawZoneResults.filter(r => r.id === raceRes.id).length === 2, 'race replay reply');
    assert.equal(b.rawZoneResults.filter(r => r.id === raceRes.id)[1]?.status, 'denied');
    assert.equal(opLogCount, opsBeforeRace + 1);

    // Owner send failure during extended zone granted still delivers granted -> released in order to observers.
    const aEntry = hostSideCatalog.get(a.peerId)!;
    const prevAGuestDc = aEntry.guestDc;
    aEntry.guestDc = { onmessage: () => { throw new Error('owner dc failed'); } };
    a.sendRaw({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'same-id', revision: '3' });
    await waitFor(() => obs.dragEvents().filter(e => e.target_kind === 'zone' && e.target_id === 'same-id' && e.peer_id === a.peerId).length >= 2, 'owner failure grant+release');
    const aSameEvs = obs.dragEvents().filter(e => e.target_kind === 'zone' && e.target_id === 'same-id' && e.peer_id === a.peerId);
    assert.deepEqual(aSameEvs.map(e => e.status), ['granted', 'released']);
    assert.equal(aSameEvs[0].token, aSameEvs[1].token);
    aEntry.guestDc = prevAGuestDc;

    // Phase 5.8: Legacy subscriber still receives free-card drag events and ZERO extended events.
    assert.equal(b.guest.beginDrag(b.item('loose-1')), true);
    await waitFor(() => legMsgs.some(m => m.type === 'SPACE_DRAG_EVENT' && m.item_id === 'loose-1' && m.status === 'granted'), 'legacy free grant');
    const freeTok = legMsgs.find(m => m.type === 'SPACE_DRAG_EVENT' && m.item_id === 'loose-1' && m.status === 'granted')!.token as string;
    assert.equal(b.guest.previewDrag(freeTok, 520, 80), true);
    assert.equal(legPreviews.length, 1);
    b.guest.cancelDrag(freeTok);
    await waitFor(() => legMsgs.some(m => m.type === 'SPACE_DRAG_EVENT' && m.token === freeTok && m.status === 'released'), 'legacy free release');
    assert.equal(legMsgs.some(m => m.target_kind === 'zone' || m.zone_id !== undefined), false);

    // Stale async dragPolicy.target callback after disconnect does not grant.
    const tGate = Promise.withResolvers<void>();
    delayNextTarget = tGate;
    const d = await connectGuestPeer('ZDragD', 'member');
    d.sendRaw({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'same-id', revision: '3' });
    await tick();
    channels.remove(d.peerId);
    tGate.resolve();
    await tick(); await tick();
    assert.equal(obs.guest.activeDrags().length, 0);

    // Capability stripping: missing operationTargets or zone strips zone_drag_version.
    for (const hasOpTargets of [false, true]) {
      let sentSnap: Record<string, unknown> | undefined;
      let dc2: any;
      const partial = hostCatalogChannels(
        spaceId, { offer() {}, sendIce() {} },
        async () => JSON.stringify({
          type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
          zone_commands_version: 1, cursor_version: 1, drag_version: 1, zone_drag_version: 1,
          space_id: spaceId, revision: '1', access_generation: '1',
          space: { title: 'Partial', preferred_view: 'board' }, offset: 0, zones: [], items: [],
        }),
        () => {
          dc2 = { readyState: 'open', bufferedAmount: 0, send(bytes: Uint8Array) { sentSnap = decode(bytes); }, close() { this.readyState = 'closed'; } };
          return {
            sctp: { maxMessageSize: 16384 }, createDataChannel: () => dc2,
            async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
            async setLocalDescription(desc: any) { this.localDescription = desc; },
            async setRemoteDescription() {}, close() {},
          } as any;
        },
        async () => JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'x', status: 'denied' }),
        undefined,
        hasOpTargets ? undefined : async () => JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: 'x', status: 'denied' }),
        undefined,
        { participants: async () => ({ ownerId: 'org', ownerName: 'O', name: 'G', role: 'member', generation: '1', expiresAtMs: null }) },
        {
          target: async req => ({ allowed: true, generation: '1', expiresAtMs: null, version: req.revision }),
          ...(hasOpTargets ? { operationTargets: async () => ({ generation: '1', expiresAtMs: null, targets: [] }) } : {}),
        },
      );
      t.after(partial.close);
      partial.handle({ type: 'ready', iceServers: [] });
      partial.handle({ type: 'admitted', peerId: 'u', publicKeyB64: 'k' });
      partial.handle({ type: 'answer', peerId: 'u', sdp: 'v=0' });
      await tick();
      dc2.onopen();
      await dc2.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
      assert.ok(sentSnap);
      assert.equal('zone_drag_version' in sentSnap!, false);
      assert.equal(sentSnap!.drag_version, 1);
    }
  });

test('Windows host organizer drag: 0 guests -> first sync survival, contention, delayed write race, grant failure order, 100-child delta and reopen token floor', async t => {
  const spaceId = 'space-org-drag';
  const orgId = 'organizer-1';
  let clockMs = 1000;
  let nextTimerId = 1;
  const timers = new Map<number, { fn: () => void; at: number }>();
  const clock = {
    now: () => clockMs,
    schedule: (fn: () => void, ms: number) => {
      const id = nextTimerId++;
      timers.set(id, { fn, at: clockMs + ms });
      return id as unknown as ReturnType<typeof setTimeout>;
    },
    cancel: (id: ReturnType<typeof setTimeout>) => {
      timers.delete(id as unknown as number);
    },
  };
  const advanceClock = (ms: number) => {
    clockMs += ms;
    const due = [...timers.entries()].filter(([, entry]) => entry.at <= clockMs).sort((a, b) => a[1].at - b[1].at);
    for (const [id, entry] of due) {
      timers.delete(id);
      entry.fn();
    }
  };

  let rev = 10n;
  let gen = '1';
  let opLogCount = 0;
  const zones = new Map<string, { zone_id: string; title: string; revision: string; board_x: number; board_y: number; board_width: number; board_height: number; board_z_index: number }>([
    ['shared-zone', { zone_id: 'shared-zone', title: 'Shared', revision: '2', board_x: 100, board_y: 100, board_width: 400, board_height: 260, board_z_index: 1 }],
    ['same-id', { zone_id: 'same-id', title: 'SameZone', revision: '1', board_x: 800, board_y: 100, board_width: 220, board_height: 160, board_z_index: 2 }],
    ['bulk-zone', { zone_id: 'bulk-zone', title: 'Bulk', revision: '1', board_x: 0, board_y: 700, board_width: 1600, board_height: 1200, board_z_index: 3 }],
  ]);
  const items = new Map<string, { item_id: string; author_device_id: string; kind: 'note'; title: string; zone_id?: string; item_revision: string; access_generation: string; board_x: number; board_y: number; board_width: number; board_height: number; board_z_index: number }>([
    ['child-1', { item_id: 'child-1', author_device_id: orgId, kind: 'note', title: 'Child1', zone_id: 'shared-zone', item_revision: '1', access_generation: '1', board_x: 120.5, board_y: 130.25, board_width: 160, board_height: 80, board_z_index: 4 }],
    ['guest-loose', { item_id: 'guest-loose', author_device_id: 'guest-a', kind: 'note', title: 'GuestLoose', item_revision: '3', access_generation: '1', board_x: 500, board_y: 200, board_width: 210, board_height: 110, board_z_index: 9 }],
    ['same-id', { item_id: 'same-id', author_device_id: orgId, kind: 'note', title: 'SameCard', item_revision: '1', access_generation: '1', board_x: 800, board_y: 350, board_width: 150, board_height: 80, board_z_index: 5 }],
  ]);
  for (let i = 0; i < 100; i++) {
    items.set(`bulk-c${i}`, {
      item_id: `bulk-c${i}`, author_device_id: orgId, kind: 'note', title: `Bulk ${i}`, zone_id: 'bulk-zone',
      item_revision: '1', access_generation: '1',
      board_x: 16 + (i % 10) * 140, board_y: 724 + Math.floor(i / 10) * 100,
      board_width: 120, board_height: 80, board_z_index: 10 + i,
    });
  }
  const bulkSnapshot = () => [...items.values()].filter(i => i.zone_id === 'bulk-zone').map(i => ({ ...i }));
  let lastMoveZoneDelta: { zoneId: string; baseZoneRev: string; zoneRev: string; x: number; y: number; items: Array<{ item_id: string; board_x: number; board_y: number }> } | undefined;

  const hostDragEvents: Array<Record<string, unknown>> = [];
  const docMutations: Array<string> = [];
  let delayCommitGate: PromiseWithResolvers<void> | undefined;
  let commitStartedGate: PromiseWithResolvers<void> | undefined;
  let lastRecordedToken = 0;
  const peerKeyMap = new Map<string, string>();
  const peerRoleMap = new Map<string, 'member' | 'viewer'>();
  const peerChannels = new Map<string, { dc: any; cursorDc?: any; failNextSend?: boolean }>();

  const buildSnapshot = () => JSON.stringify({
    type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
    zone_commands_version: 1, cursor_version: 1, drag_version: 1, zone_drag_version: 1,
    space_id: spaceId, revision: String(rev), access_generation: gen,
    space: { title: 'OrgDrag', preferred_view: 'board' }, offset: 0,
    zones: [...zones.values()],
    items: [...items.values()].map(it => ({ ...it, access_generation: gen })),
  });

  const makeChannels = (initialToken = 0) => hostCatalogChannels(
    spaceId,
    { offer() {}, sendIce() {} },
    async () => buildSnapshot(),
    () => {
      const state: { dc: any; cursorDc?: any; failNextSend?: boolean } = { dc: null };
      const dc: any = {
        readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
        onopen: null, onclose: null, onerror: null, onmessage: null,
        sent: [] as Array<Record<string, unknown>>,
        send(bytes: Uint8Array) {
          if (state.failNextSend) {
            state.failNextSend = false;
            throw new Error('send failed');
          }
          this.sent.push(decode(bytes));
        },
        close() { this.readyState = 'closed'; this.onclose?.(); },
      };
      state.dc = dc;
      const pc: any = {
        sctp: { maxMessageSize: 65536 },
        createDataChannel: () => dc,
        ondatachannel: null,
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d: any) { this.localDescription = d; },
        async setRemoteDescription() {},
        async addIceCandidate() {},
        close() {},
      };
      (pc as any).__state = state;
      return pc;
    },
    async () => JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'x', status: 'denied' }),
    undefined,
    async () => JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: 'x', status: 'denied' }),
    async req => {
      if (lastMoveZoneDelta && req.baseGeneration === gen && BigInt(req.baseRevision) + 1n === rev) {
        return JSON.stringify({
          type: 'SPACE_CATALOG_CHANGED', base: req.baseRevision, revision: String(rev),
          zone_delta: {
            version: 1, kind: 'move_zone', access_generation: gen,
            zone_id: lastMoveZoneDelta.zoneId,
            base_zone_revision: lastMoveZoneDelta.baseZoneRev,
            zone_revision: lastMoveZoneDelta.zoneRev,
            board_x: lastMoveZoneDelta.x, board_y: lastMoveZoneDelta.y,
            items: lastMoveZoneDelta.items,
          },
        });
      }
      return JSON.stringify({ type: 'SPACE_CATALOG_CHANGED', revision: String(rev) });
    },
    {
      participants: async req => ({
        ownerId: orgId, ownerName: 'Org', name: req.peerId,
        role: peerRoleMap.get(req.peerId) ?? 'member',
        generation: gen, expiresAtMs: null,
      }),
    },
    {
      clock,
      initialDragToken: initialToken,
      onDragToken: tok => { if (tok > lastRecordedToken) lastRecordedToken = tok; },
      onDrag: ev => { hostDragEvents.push({ ...ev }); },
      target: async req => {
        if (peerRoleMap.get(req.peerId) !== 'member') {
          return { allowed: false, generation: gen, expiresAtMs: null, version: '' };
        }
        if (req.targetKind === 'zone') {
          const z = zones.get(req.targetId ?? '');
          const ok = Boolean(z && z.revision === req.revision);
          return { allowed: ok, generation: gen, expiresAtMs: null, targetKind: 'zone', targetId: req.targetId, zoneId: null, version: ok ? z!.revision : '' };
        }
        const it = items.get(req.targetId ?? req.itemId ?? '');
        if (!it) return { allowed: false, generation: gen, expiresAtMs: null, version: '' };
        if (req.zoneId) {
          const z = zones.get(req.zoneId);
          const ok = Boolean(z && it.zone_id === req.zoneId && it.item_revision === req.revision && z.revision === req.zoneRevision);
          return { allowed: ok, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: req.zoneId, version: ok ? `${it.item_revision}:${z!.revision}` : '' };
        }
        const ok = !it.zone_id && it.item_revision === req.revision;
        return { allowed: ok, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: null, version: ok ? it.item_revision : '' };
      },
      operationTargets: async () => ({
        generation: gen, expiresAtMs: null,
        targets: [{ kind: 'zone', id: 'shared-zone', parent: '' }],
      }),
      organizerTarget: async req => {
        if (req.targetKind === 'zone') {
          const z = zones.get(req.targetId);
          const ok = Boolean(z && z.revision === req.revision);
          return { allowed: ok, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'zone', targetId: req.targetId, zoneId: null, version: ok ? z!.revision : '' };
        }
        const it = items.get(req.targetId);
        if (!it) return { allowed: false, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: req.targetId, zoneId: req.zoneId ?? null, version: '' };
        if (req.zoneId) {
          const z = zones.get(req.zoneId);
          const ok = Boolean(z && it.zone_id === req.zoneId && it.item_revision === req.revision && z.revision === req.zoneRevision);
          return { allowed: ok, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: req.zoneId, version: ok ? `${it.item_revision}:${z!.revision}` : '' };
        }
        const ok = !it.zone_id && it.item_revision === req.revision;
        return { allowed: ok, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: null, version: ok ? it.item_revision : '' };
      },
      organizerCommit: async req => {
        if (commitStartedGate) {
          commitStartedGate.resolve();
          commitStartedGate = undefined;
        }
        if (delayCommitGate) {
          await delayCommitGate.promise;
        }
        if (req.expectedGeneration !== gen) return JSON.stringify({ status: 'denied' });
        if (req.targetKind === 'zone') {
          const z = zones.get(req.targetId);
          if (!z || z.revision !== req.expectedVersion) {
            return JSON.stringify({ status: 'conflict', revision: String(rev) });
          }
          const dx = req.x - z.board_x;
          const dy = req.y - z.board_y;
          const oldRev = z.revision;
          const nextZoneRev = String(BigInt(z.revision) + 1n);
          z.board_x = req.x;
          z.board_y = req.y;
          z.revision = nextZoneRev;
          const movedItems: Array<{ item_id: string; board_x: number; board_y: number }> = [];
          for (const it of items.values()) {
            if (it.zone_id === z.zone_id) {
              it.board_x += dx;
              it.board_y += dy;
              movedItems.push({ item_id: it.item_id, board_x: it.board_x, board_y: it.board_y });
            }
          }
          rev += 1n;
          opLogCount += 1;
          docMutations.push(`zone:${z.zone_id}@${rev}`);
          lastMoveZoneDelta = { zoneId: z.zone_id, baseZoneRev: oldRev, zoneRev: nextZoneRev, x: z.board_x, y: z.board_y, items: movedItems };
          return JSON.stringify({ status: 'applied', revision: String(rev) });
        }
        const it = items.get(req.targetId);
        if (!it) return JSON.stringify({ status: 'denied' });
        if (req.zoneId) {
          const z = zones.get(req.zoneId);
          if (!z || it.zone_id !== req.zoneId || `${it.item_revision}:${z.revision}` !== req.expectedVersion) {
            return JSON.stringify({ status: 'conflict', revision: String(rev) });
          }
          it.board_x = req.x;
          it.board_y = req.y;
          it.item_revision = String(BigInt(it.item_revision) + 1n);
          z.revision = String(BigInt(z.revision) + 1n);
          rev += 1n;
          opLogCount += 1;
          lastMoveZoneDelta = undefined;
          docMutations.push(`card:${it.item_id}@${rev}`);
          return JSON.stringify({ status: 'applied', revision: String(rev) });
        }
        if (it.zone_id || it.item_revision !== req.expectedVersion) {
          return JSON.stringify({ status: 'conflict', revision: String(rev) });
        }
        it.board_x = req.x;
        it.board_y = req.y;
        it.item_revision = String(BigInt(it.item_revision) + 1n);
        rev += 1n;
        opLogCount += 1;
        lastMoveZoneDelta = undefined;
        docMutations.push(`card:${it.item_id}@${rev}`);
        return JSON.stringify({ status: 'applied', revision: String(rev) });
      },
    },
  );

  // Use direct hostCatalogChannels peers for deterministic clock/race assertions.
  let channels = makeChannels(0);
  t.after(() => channels.close());
  channels.handle({ type: 'ready', iceServers: [] });

  const connectDirectPeer = async (peerId: string, role: 'member' | 'viewer' = 'member') => {
    const key = `key-${peerId}`;
    peerKeyMap.set(peerId, key);
    peerRoleMap.set(peerId, role);
    const pcs: any[] = [];
    // Attach by wrapping? Instead use a lightweight second helper via captured peerChannels on pc creation.
    void pcs;
    return key;
  };
  void connectDirectPeer;

  // 1. 0-guest organizer drag & preview (rate limit 50ms, bounds, zero drift), no doc mutation.
  assert.equal(await channels.beginOrganizerDrag({ targetKind: 'zone', targetId: 'shared-zone', revision: '99' }), null);
  const zTok0 = await channels.beginOrganizerDrag({ targetKind: 'zone', targetId: 'shared-zone', revision: '2' });
  assert.ok(zTok0);
  assert.equal(channels.previewOrganizerDrag(zTok0!, 200.5, 150.25), true);
  assert.equal(channels.previewOrganizerDrag(zTok0!, 205, 155), false); // < 50ms dropped
  assert.equal(channels.previewOrganizerDrag(zTok0!, 1e7 + 1, 0), false); // out of bounds
  advanceClock(50);
  assert.equal(channels.previewOrganizerDrag(zTok0!, 220.5, 160.25), true);
  const derivedChild = channels.displayPosition(items.get('child-1')!, zones.get('shared-zone')!);
  assert.equal(derivedChild?.x, 220.5 + 20.5);
  assert.equal(derivedChild?.y, 160.25 + 30.25);
  assert.equal(docMutations.length, 0);
  assert.equal(opLogCount, 0);

  // 2. First guest syncs v2 while organizer holds drag -> lease survives & blocks guest child grab.
  const createdPcs: any[] = [];
  const channelsWithPeers = hostCatalogChannels(
    spaceId, { offer() {}, sendIce() {} }, async () => buildSnapshot(),
    () => {
      const state: { dc: any; cursorDc?: any; failNextSend?: boolean } = { dc: null };
      const dc: any = {
        readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
        onopen: null, onclose: null, onerror: null, onmessage: null,
        sent: [] as Array<Record<string, unknown>>,
        send(bytes: Uint8Array) {
          if (state.failNextSend) { state.failNextSend = false; throw new Error('boom'); }
          this.sent.push(decode(bytes));
        },
        close() { this.readyState = 'closed'; this.onclose?.(); },
      };
      state.dc = dc;
      const pc: any = {
        sctp: { maxMessageSize: 65536 },
        createDataChannel: () => dc,
        ondatachannel: null,
        async createOffer() { return { type: 'offer', sdp: 'v=0' }; },
        async setLocalDescription(d: any) { this.localDescription = d; },
        async setRemoteDescription() {},
        async addIceCandidate() {},
        close() {},
        __state: state,
      };
      createdPcs.push(pc);
      return pc;
    },
    async () => JSON.stringify({ type: 'SPACE_MOVE_RESULT', id: 'x', status: 'denied' }),
    undefined,
    async () => JSON.stringify({ type: 'SPACE_ZONE_RESULT', id: 'x', status: 'denied' }),
    async req => {
      if (lastMoveZoneDelta && req.baseGeneration === gen && BigInt(req.baseRevision) + 1n === rev) {
        return JSON.stringify({
          type: 'SPACE_CATALOG_CHANGED', base: req.baseRevision, revision: String(rev),
          zone_delta: {
            version: 1, kind: 'move_zone', access_generation: gen,
            zone_id: lastMoveZoneDelta.zoneId,
            base_zone_revision: lastMoveZoneDelta.baseZoneRev,
            zone_revision: lastMoveZoneDelta.zoneRev,
            board_x: lastMoveZoneDelta.x, board_y: lastMoveZoneDelta.y,
            items: lastMoveZoneDelta.items,
          },
        });
      }
      return JSON.stringify({ type: 'SPACE_CATALOG_CHANGED', revision: String(rev) });
    },
    {
      participants: async req => ({
        ownerId: orgId, ownerName: 'Org', name: req.peerId,
        role: peerRoleMap.get(req.peerId) ?? 'member',
        generation: gen, expiresAtMs: null,
      }),
    },
    {
      clock,
      initialDragToken: lastRecordedToken,
      onDragToken: tok => { if (tok > lastRecordedToken) lastRecordedToken = tok; },
      onDrag: ev => { hostDragEvents.push({ ...ev }); },
      target: async req => {
        if (peerRoleMap.get(req.peerId) !== 'member') return { allowed: false, generation: gen, expiresAtMs: null, version: '' };
        if (req.targetKind === 'zone') {
          const z = zones.get(req.targetId ?? '');
          const ok = Boolean(z && z.revision === req.revision);
          return { allowed: ok, generation: gen, expiresAtMs: null, targetKind: 'zone', targetId: req.targetId, zoneId: null, version: ok ? z!.revision : '' };
        }
        const it = items.get(req.targetId ?? req.itemId ?? '');
        if (!it) return { allowed: false, generation: gen, expiresAtMs: null, version: '' };
        if (req.zoneId) {
          const z = zones.get(req.zoneId);
          const ok = Boolean(z && it.zone_id === req.zoneId && it.item_revision === req.revision && z.revision === req.zoneRevision);
          return { allowed: ok, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: req.zoneId, version: ok ? `${it.item_revision}:${z!.revision}` : '' };
        }
        const ok = !it.zone_id && it.item_revision === req.revision;
        return { allowed: ok, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: null, version: ok ? it.item_revision : '' };
      },
      operationTargets: async () => ({
        generation: gen, expiresAtMs: null,
        targets: [{ kind: 'zone', id: 'shared-zone', parent: '' }],
      }),
      organizerTarget: async req => {
        if (req.targetKind === 'zone') {
          const z = zones.get(req.targetId);
          const ok = Boolean(z && z.revision === req.revision);
          return { allowed: ok, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'zone', targetId: req.targetId, zoneId: null, version: ok ? z!.revision : '' };
        }
        const it = items.get(req.targetId);
        if (!it) return { allowed: false, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: req.targetId, zoneId: req.zoneId ?? null, version: '' };
        if (req.zoneId) {
          const z = zones.get(req.zoneId);
          const ok = Boolean(z && it.zone_id === req.zoneId && it.item_revision === req.revision && z.revision === req.zoneRevision);
          return { allowed: ok, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: req.zoneId, version: ok ? `${it.item_revision}:${z!.revision}` : '' };
        }
        const ok = !it.zone_id && it.item_revision === req.revision;
        return { allowed: ok, organizerDeviceId: orgId, generation: gen, expiresAtMs: null, targetKind: 'card', targetId: it.item_id, zoneId: null, version: ok ? it.item_revision : '' };
      },
      organizerCommit: async req => {
        if (commitStartedGate) { commitStartedGate.resolve(); commitStartedGate = undefined; }
        if (delayCommitGate) await delayCommitGate.promise;
        if (req.expectedGeneration !== gen) return JSON.stringify({ status: 'denied' });
        if (req.targetKind === 'zone') {
          const z = zones.get(req.targetId);
          if (!z || z.revision !== req.expectedVersion) return JSON.stringify({ status: 'conflict', revision: String(rev) });
          const dx = req.x - z.board_x, dy = req.y - z.board_y;
          const oldRev = z.revision, nextZRev = String(BigInt(z.revision) + 1n);
          z.board_x = req.x; z.board_y = req.y; z.revision = nextZRev;
          const moved: Array<{ item_id: string; board_x: number; board_y: number }> = [];
          for (const it of items.values()) {
            if (it.zone_id === z.zone_id) { it.board_x += dx; it.board_y += dy; moved.push({ item_id: it.item_id, board_x: it.board_x, board_y: it.board_y }); }
          }
          rev += 1n; opLogCount += 1; docMutations.push(`zone:${z.zone_id}@${rev}`);
          lastMoveZoneDelta = { zoneId: z.zone_id, baseZoneRev: oldRev, zoneRev: nextZRev, x: z.board_x, y: z.board_y, items: moved };
          return JSON.stringify({ status: 'applied', revision: String(rev) });
        }
        const it = items.get(req.targetId);
        if (!it) return JSON.stringify({ status: 'denied' });
        if (req.zoneId) {
          const z = zones.get(req.zoneId);
          if (!z || it.zone_id !== req.zoneId || `${it.item_revision}:${z.revision}` !== req.expectedVersion) {
            return JSON.stringify({ status: 'conflict', revision: String(rev) });
          }
          it.board_x = req.x; it.board_y = req.y; it.item_revision = String(BigInt(it.item_revision) + 1n); z.revision = String(BigInt(z.revision) + 1n);
          rev += 1n; opLogCount += 1; lastMoveZoneDelta = undefined; docMutations.push(`card:${it.item_id}@${rev}`);
          return JSON.stringify({ status: 'applied', revision: String(rev) });
        }
        if (it.zone_id || it.item_revision !== req.expectedVersion) return JSON.stringify({ status: 'conflict', revision: String(rev) });
        it.board_x = req.x; it.board_y = req.y; it.item_revision = String(BigInt(it.item_revision) + 1n);
        rev += 1n; opLogCount += 1; lastMoveZoneDelta = undefined; docMutations.push(`card:${it.item_id}@${rev}`);
        return JSON.stringify({ status: 'applied', revision: String(rev) });
      },
    },
  );
  t.after(() => channelsWithPeers.close());
  channelsWithPeers.handle({ type: 'ready', iceServers: [] });
  channels.close();
  channels = channelsWithPeers;

  const attachPeer = async (peerId: string, role: 'member' | 'viewer') => {
    peerRoleMap.set(peerId, role);
    const idx = createdPcs.length;
    channels.handle({ type: 'admitted', peerId, role, publicKeyB64: `k-${peerId}` });
    channels.handle({ type: 'answer', peerId, sdp: 'v=0' });
    await tick();
    const pc = createdPcs[idx];
    const st = pc.__state as { dc: any; cursorDc?: any; failNextSend?: boolean };
    st.dc.onopen?.();
    await st.dc.onmessage({ data: encode({ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }) });
    const cursorSent: Array<Record<string, unknown>> = [];
    const cursorDc: any = {
      label: 'downdone-space-cursor-v1', ordered: false, maxRetransmits: 0, maxPacketLifeTime: null,
      readyState: 'open', bufferedAmount: 0, binaryType: 'arraybuffer',
      onclose: null, onerror: null, onmessage: null,
      send(bytes: Uint8Array) { cursorSent.push(decode(bytes)); },
      close() { this.readyState = 'closed'; },
    };
    st.cursorDc = cursorDc;
    pc.ondatachannel({ channel: cursorDc });
    await tick();
    await tick();
    await st.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: 1 }) });
    peerChannels.set(peerId, st);
    return { pc, dc: st.dc, cursorDc, cursorSent, state: st };
  };

  // Start drag with 0 guests on channelsWithPeers, then attach first guest.
  const zTokLive = await channels.beginOrganizerDrag({ targetKind: 'zone', targetId: 'shared-zone', revision: '2' });
  assert.ok(zTokLive && BigInt(zTokLive) > BigInt(zTok0!));
  const pA = await attachPeer('guest-a', 'member');
  const pObs = await attachPeer('guest-obs', 'viewer');
  assert.equal(channels.activeDrags().length, 1);
  assert.equal(channels.activeDrags()[0].token, zTokLive);

  // GuestA tries to grab child of organizer-held zone -> denied.
  pA.dc.sent.length = 0;
  await pA.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', target_kind: 'card', target_id: 'child-1', revision: '1', zone_id: 'shared-zone', zone_revision: '2' }) });
  assert.equal(pA.dc.sent.at(-1).status, 'denied');
  assert.equal(pA.dc.sent.at(-1).token, '0');

  // Delayed write race: hold organizerCommit, fire competing guest BEGIN while commit is in flight.
  delayCommitGate = Promise.withResolvers<void>();
  commitStartedGate = Promise.withResolvers<void>();
  pA.dc.sent.length = 0;
  pObs.dc.sent.length = 0;
  const finishPromise = channels.finishOrganizerDrag({
    token: zTokLive!, targetKind: 'zone', targetId: 'shared-zone', revision: '2', x: 180, y: 140,
  });
  await commitStartedGate.promise;
  // Document still untouched until commit completes!
  assert.equal(docMutations.length, 0);
  // Queue a competing guest begin while organizerCommit is suspended.
  const racingBegin = pA.dc.onmessage({
    data: encode({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'shared-zone', revision: '2' }),
  });
  await tick();
  // Release delayed commit -> applied -> racing stale guest begin sees revision 3 mismatch -> denied.
  delayCommitGate.resolve();
  delayCommitGate = undefined;
  const finRes = await finishPromise;
  await racingBegin;
  assert.equal(finRes.status, 'applied');
  assert.equal(docMutations.length, 1);
  assert.equal(pA.dc.sent.find((m: any) => m.type === 'SPACE_DRAG_EVENT' && m.status === 'released')?.token, zTokLive);
  assert.equal(pA.dc.sent.find((m: any) => m.type === 'SPACE_DRAG_EVENT' && m.status === 'denied')?.token, '0');

  // 3. Same-id separation + guest->organizer contention & preview delivery.
  hostDragEvents.length = 0;
  pA.dc.sent.length = 0;
  await pA.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'same-id', revision: '1' }) });
  const gSameTok = pA.dc.sent.at(-1).token as string;
  // Organizer denied on same zone, allowed on same-id FREE card.
  assert.equal(await channels.beginOrganizerDrag({ targetKind: 'zone', targetId: 'same-id', revision: '1' }), null);
  const orgSameFreeTok = await channels.beginOrganizerDrag({ targetKind: 'card', targetId: 'same-id', revision: '1' });
  assert.ok(orgSameFreeTok && orgSameFreeTok !== gSameTok);
  // Guest preview arrives on host onDrag.
  advanceClock(60);
  pA.cursorDc.onmessage({ data: encode({ type: 'SPACE_DRAG_PREVIEW', token: gSameTok, seq: '1', x: '815.5', y: '122.25' }) });
  assert.equal(hostDragEvents.some(e => e.status === 'preview' && e.token === gSameTok && (e.point as any)?.x === 815.5 && (e.point as any)?.y === 122.25), true);
  assert.equal(channels.cancelOrganizerDrag(orgSameFreeTok!), true);
  await pA.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_CANCEL', token: gSameTok }) });

  // 4. Grant failure ordering: guest-a fails send -> guest-obs sees granted BEFORE released.
  pObs.dc.sent.length = 0;
  hostDragEvents.length = 0;
  pA.state.failNextSend = true;
  await pA.dc.onmessage({ data: encode({ type: 'SPACE_DRAG_BEGIN', item_id: 'guest-loose', revision: '3' }) });
  const obsEvs = pObs.dc.sent.filter((m: any) => m.type === 'SPACE_DRAG_EVENT');
  assert.equal(obsEvs.length, 2);
  assert.equal(obsEvs[0].status, 'granted');
  assert.equal(obsEvs[1].status, 'released');
  assert.equal(hostDragEvents[0].status, 'granted');
  assert.equal(hostDragEvents[1].status, 'released');

  // Re-attach guest-a for bulk-zone 100-child delta test.
  const pA2 = await attachPeer('guest-a', 'member');
  const bulk0 = bulkSnapshot();
  pA2.dc.sent.length = 0;
  pObs.dc.sent.length = 0;
  const bulkTok = await channels.beginOrganizerDrag({ targetKind: 'zone', targetId: 'bulk-zone', revision: '1' });
  assert.ok(bulkTok);
  advanceClock(60);
  pObs.cursorSent.length = 0;
  assert.equal(channels.previewOrganizerDrag(bulkTok!, -40.25, 740.5), true);
  assert.equal(pObs.cursorSent.length, 1);
  assert.equal(pObs.cursorSent[0].token, bulkTok);
  const preBulkOps = opLogCount;
  const bulkFin = await channels.finishOrganizerDrag({
    token: bulkTok!, targetKind: 'zone', targetId: 'bulk-zone', revision: '1', x: -40.25, y: 740.5,
  });
  await tick(); await tick();
  assert.equal(bulkFin.status, 'applied');
  assert.equal(opLogCount, preBulkOps + 1);
  const deltaA = pA2.dc.sent.find((m: any) => m.type === 'SPACE_CATALOG_CHANGED');
  const deltaObs = pObs.dc.sent.find((m: any) => m.type === 'SPACE_CATALOG_CHANGED');
  assert.equal(deltaA?.zone_delta?.kind, 'move_zone');
  assert.equal(deltaObs?.zone_delta?.items?.length, 100);
  for (const orig of bulk0) {
    const cur = items.get(orig.item_id)!;
    assert.equal(cur.item_revision, orig.item_revision);
    assert.equal(cur.board_x, orig.board_x - 40.25);
    assert.equal(cur.board_y, orig.board_y + 40.5);
  }

  // 5. Reopen token floor: close releases active drag; new instance rejects old token.
  const expTok = await channels.beginOrganizerDrag({ targetKind: 'card', targetId: 'guest-loose', revision: '3' });
  assert.ok(expTok);
  channels.close();
  const reopened = makeChannels(lastRecordedToken);
  t.after(() => reopened.close());
  const nextTok = await reopened.beginOrganizerDrag({ targetKind: 'card', targetId: 'guest-loose', revision: '3' });
  assert.ok(nextTok && BigInt(nextTok) > BigInt(expTok!));
  assert.equal((await reopened.finishOrganizerDrag({
    token: expTok!, targetKind: 'card', targetId: 'guest-loose', revision: '3', x: 1, y: 2,
  })).status, 'denied');
  // Expire via TTL -> late finish denied.
  advanceClock(2000);
  assert.equal((await reopened.finishOrganizerDrag({
    token: nextTok!, targetKind: 'card', targetId: 'guest-loose', revision: '3', x: 1, y: 2,
  })).status, 'denied');
});
