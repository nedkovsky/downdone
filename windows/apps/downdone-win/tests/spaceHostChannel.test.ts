import test from 'node:test';
import assert from 'node:assert/strict';
import { hostCatalogChannels } from '../src/p2p/spaceHostChannel.ts';
import { catalogReader } from '../src/p2p/spaceGuestChannel.ts';

const tick = () => new Promise(resolve => setImmediate(resolve));
const encode = msg => new TextEncoder().encode(JSON.stringify(msg)).buffer;
const request = { type: 'SPACE_SYNC_REQUEST' };

function setup(t, page) {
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
  const channels = hostCatalogChannels('space-test', {
    offer: (peer, sdp) => offers.push([peer, sdp]), sendIce: () => {},
  }, page, cfg => { assert.deepEqual(cfg.iceServers, []); return pc; });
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
  return { pc, dc, event, open, sent };
}

test('host catalog → guest reader: fetch every page against native identity and negotiated size', async t => {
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
  const reader = catalogReader(bytes => { delivery = dc.onmessage({ data: bytes.buffer }); }, page => results.push(page));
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
