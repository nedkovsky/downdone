import test from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { EventEmitter, on } from 'node:events';
import { catalogReader, connectSpaceGuest } from '../src/p2p/spaceGuestChannel.ts';

const row = id => ({ item_id: String(id), title: 'Каталог' });
const frame = changes => new TextEncoder().encode(JSON.stringify({
  type: 'SPACE_CATALOG_SNAPSHOT', revision: '9007199254740993', offset: 0,
  space: { title: 'Съёмка', preferred_view: 'board' }, items: [row(1)], ...changes,
})).buffer;
const parse = bytes => JSON.parse(new TextDecoder().decode(bytes));

test('catalog reader publishes complete revisions, counts tombstones, restarts on a newer revision', () => {
  const requests = [], results = [];
  const reader = catalogReader(b => requests.push(parse(b)), catalog => results.push(catalog));
  reader.refresh();
  reader.refresh();
  assert.deepEqual(requests, [{ type: 'SPACE_SYNC_REQUEST' }]);
  reader.read(frame({ next: 9 }));
  assert.deepEqual(requests[1], { type: 'SPACE_SYNC_REQUEST', offset: 9, revision: '9007199254740993' });
  reader.read(frame({ revision: '9007199254740994', next: 3, items: [row(2)] }));
  assert.equal(results.length, 0);
  reader.read(frame({ revision: '9007199254740994', offset: 3, items: [row(3)] }));
  assert.deepEqual(results[0].items, [row(2), row(3)]);
  reader.refresh();
  assert.throws(() => reader.read(frame({})));
  assert.equal(results.length, 1);
});

test('rejects malformed frames, duplicate rows, mixed revisions, loops, gaps and out-of-range cursors', () => {
  for (const data of ['{}', new Uint8Array([255]).buffer, new ArrayBuffer(262145),
    ...[{ next: 0 }, { next: 1.5 }, { next: 20001 }, { next: 1, items: [row(1), row(2)] },
      { revision: 1 }, { revision: '-1' }, { revision: '18446744073709551616' },
      { items: Array.from({ length: 251 }, (_, i) => row(i)) }, { items: [row(1), row(1)] }].map(frame)]) {
    const r = catalogReader(() => {}, () => assert.fail('published incomplete catalog'));
    r.refresh();
    assert.throws(() => r.read(data));
  }
  for (const page of [{ offset: 1 }, { offset: 3 }, { offset: 2, revision: '6' }, { offset: 2, next: 2 },
    { offset: 2, items: [row(1)] }, { offset: 0 }, { offset: 2, space: { title: 'Changed', preferred_view: 'list' } }]) {
    const r = catalogReader(() => {}, () => assert.fail('published invalid catalog'));
    r.refresh();
    r.read(frame({ next: 2 }));
    assert.throws(() => r.read(frame({ items: [row(2)], ...page })));
  }
});

test('20k catalog stays private until the last of 80 pages, item 20001 rejected', () => {
  let published;
  const reader = catalogReader(() => {}, result => published = result);
  reader.refresh();
  for (let offset = 0; offset < 20000; offset += 250) {
    assert.equal(published, undefined);
    reader.read(frame({ offset, items: Array.from({ length: 250 }, (_, i) => row(offset + i)),
      next: offset < 19750 ? offset + 250 : undefined }));
  }
  assert.equal(published.items.length, 20000);
  reader.refresh();
  reader.read(frame({ next: 20000 }));
  assert.throws(() => reader.read(frame({ offset: 20000, items: [row('extra')] })));
});

test('adapter buffers early ICE, signs answer, accepts only the expected binary channel and stops on pause',
  { timeout: 5000 }, async t => {
    const bus = new EventEmitter();
    const outgoing = on(bus, 'outgoing');
    const next = async () => (await outgoing.next()).value[0];
    const socket = { send: raw => bus.emit('outgoing', JSON.parse(raw)), close() {} };
    const incoming = msg => socket.onmessage({ data: JSON.stringify(msg) });
    const events = [], ice = [], requests = [];
    const peer = {
      async setRemoteDescription() { this.remote = true; },
      async addIceCandidate(c) { assert.ok(this.remote); ice.push(c.candidate); },
      async createAnswer() { return { type: 'answer', sdp: 'v=0' }; },
      async setLocalDescription(desc) { this.localDescription = desc; },
      close() { this.closed = true; },
    };
    const guest = connectSpaceGuest('https://dd.denbych.com/space/space-test?i=demo#' + randomBytes(32).toString('base64url'),
      'Alice', '0023', e => events.push(e), config => { assert.deepEqual(config.iceServers, []); return peer; }, () => socket);
    t.after(guest.close);
    incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
    const { deviceId } = await next();
    incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
    incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role: 'viewer', organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
    for (const candidate of ['candidate:1 typ host', 'candidate:2 typ relay']) {
      incoming({ type: 'SPACE_ICE_CANDIDATE', fromPeerId: 'host', candidate });
    }
    incoming({ type: 'SPACE_OFFER', fromPeerId: 'host', sdp: 'v=0' });
    const answer = await next();
    assert.equal(answer.type, 'SPACE_ANSWER');
    assert.equal(answer.signature.length, 86);
    assert.deepEqual(ice, ['candidate:1 typ host']);
    const channel = {
      label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open',
      close() { this.closed = true; },
      send(data) { assert.ok(data instanceof Uint8Array); requests.push(parse(data)); },
    };
    const other = { ...channel, label: 'other' };
    peer.ondatachannel({ channel: other });
    assert.equal(other.closed, true);
    peer.ondatachannel({ channel });
    assert.equal(channel.binaryType, 'arraybuffer');
    assert.deepEqual(requests, [{ type: 'SPACE_SYNC_REQUEST' }]);
    channel.onmessage({ data: frame({ next: 2 }) });
    assert.deepEqual(events.map(e => e.type), ['checking', 'admitted']);
    channel.onmessage({ data: frame({ offset: 2, items: [row(2)] }) });
    assert.deepEqual(events.at(-1).catalog.items, [row(1), row(2)]);
    incoming({ type: 'SPACE_PAUSED' });
    assert.ok(channel.closed && peer.closed);
    channel.onmessage({ data: frame({}) });
    assert.deepEqual(events.at(-1), { type: 'ended', code: 'SPACE_PAUSED' });
  });

test('live changes coalesce while fetching and an obsolete result stays invisible', () => {
  const requests = [], results = [];
  const reader = catalogReader(b => requests.push(parse(b)), catalog => results.push(catalog));
  reader.refresh();
  reader.read(frame({revision:'1'}));
  const change = revision => reader.read(frame({ type: 'SPACE_CATALOG_CHANGED', revision }));
  change('1');
  change('2');
  change('3');
  assert.equal(requests.length, 2);
  reader.read(frame({revision:'2'}));
  assert.equal(requests.length, 3);
  reader.read(frame({revision:'3'}));
  assert.deepEqual(results.map(r => r.revision), ['1','3']);
});

test('single-row update preserves previous snapshot, revision gaps request fresh pages', () => {
  const requests = [], results = [];
  const reader = catalogReader(b => requests.push(parse(b)), catalog => results.push(catalog));
  reader.refresh();
  reader.read(frame({revision:'1'}));
  const update = {type:'SPACE_CATALOG_CHANGED', base:'1', revision:'2', replacement:{...row(1), title:'edited'}};
  reader.read(frame(update));
  assert.equal(requests.length, 1);
  assert.equal(results[0].items[0].title, 'Каталог');
  assert.equal(results[1].items[0].title, 'edited');
  reader.read(frame({...update, revision:'4'}));
  assert.equal(results.length, 2);
  assert.equal(requests.length, 2);
});
