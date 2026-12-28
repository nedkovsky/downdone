import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { hostCatalogChannels } from '../src/p2p/spaceHostChannel.ts';
import { catalogReader } from '../src/p2p/spaceGuestChannel.ts';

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
