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
  assert.deepEqual(requests, [{ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }]);
  reader.read(frame({ next: 9 }));
  assert.deepEqual(requests[1], { type: 'SPACE_SYNC_REQUEST', catalog_version: 2, offset: 9, revision: '9007199254740993' });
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
    assert.deepEqual(requests, [{ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }]);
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

test('member signs the current row, matches move replies by ID and refreshes on conflict', async t => {
  const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
  const { canMoveCard } = await import('../src/p2p/spaceGuestChannel.ts');
  const events = [], writes = [];
  const bus = new EventEmitter();
  const outgoing = on(bus, 'join');
  const socket = { send: raw => bus.emit('join', JSON.parse(raw)), close() {} };
  const incoming = msg => socket.onmessage({ data: JSON.stringify(msg) });
  const peer = { close() {} };
  const channel = {
    label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null, readyState: 'open',
    close() { this.readyState = 'closed'; }, send(data) { writes.push(parse(data)); },
  };
  const guest = connectSpaceGuest('https://dd.denbych.com/space/space-demo?i=test#' + randomBytes(32).toString('base64url'),
    'Guest', '0023', e => events.push(e), () => peer, () => socket);
  t.after(guest.close);
  incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
  const { deviceId, publicKeyB64 } = (await outgoing.next()).value[0];
  incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
  incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role: 'member', organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
  peer.ondatachannel({ channel });
  const card = { ...row(1), board_x: 11, board_y: -1, board_width: 250, board_height: 120,
    board_z_index: 3, item_revision: '9007199254740993', access_generation: '18446744073709551615' };
  const publish = () => channel.onmessage({ data: frame({ items: [card] }) });
  publish();
  const item = events.at(-1).catalog.items[0];
  assert.ok(canMoveCard('member', item));
  assert.equal(canMoveCard('viewer', item), false);
  for (const changes of [{ zone_id: 'zone' }, { deleted: true }, { board_width: -1 }, { board_x: NaN },
      { board_z_index: 1.5 }, { item_id: 'bad|id' }, { item_revision: '1,"key":2' },
      { access_generation: '18446744073709551616' }]) {
    assert.equal(canMoveCard('member', { ...card, ...changes }), false);
  }
  await assert.rejects(guest.move(item, Infinity, 12));
  await assert.rejects(guest.move({ ...item }, 1, 2));
  const request = guest.move(item, -5, 123.25);
  await assert.rejects(guest.move(item, 1, 2));
  const id = await request;
  assert.equal(writes.length, 2);
  const { type, operation } = writes.at(-1);
  assert.equal(type, 'SPACE_MOVE');
  assert.match(operation, /"base_item_revision":9007199254740993,"access_generation":18446744073709551615}/);
  const op = JSON.parse(operation);
  assert.equal(op.op_id, id);
  assert.equal(op.space_id, 'space-demo');
  assert.equal(op.author_device_id, deviceId);
  assert.equal(op.target_item_id, card.item_id);
  assert.equal(op.action, 'move_item');
  assert.deepEqual(JSON.parse(op.payload_json), {
    board_position: { x: -5, y: 123.25, width: 250, height: 120, z_index: 3 },
  });
  // Decode the two fields without rounding them into JavaScript numbers.
  const canonical = await canonicalOperationBytes({ ...op, base_item_revision: card.item_revision,
    access_generation: card.access_generation });
  const key = await crypto.subtle.importKey('raw', Buffer.from(publicKeyB64, 'base64url'),
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
  assert.ok(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key,
    Buffer.from(op.signature_b64, 'base64url'), canonical));
  const respond = (id, status) => channel.onmessage({ data: frame({ type: 'SPACE_MOVE_RESULT', id, status }) });
  respond('wrong-id', 'applied');
  await assert.rejects(guest.move(item, 1, 2));
  respond(id, 'conflict');
  assert.deepEqual(events.at(-1), { type: 'moveResult', id, status: 'conflict' });
  assert.deepEqual(writes.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
  await assert.rejects(guest.move(item, 1, 2));
  publish();
  await assert.rejects(guest.move(item, 1, 2));
  const current = events.at(-1).catalog.items[0];
  const second = await guest.move(current, 1, 2);
  respond(second, 'applied');
  assert.deepEqual(events.at(-1), { type: 'moveResult', id: second, status: 'applied' });
  assert.equal(current.board_x, 11);
  const stale = guest.move(current, 3, 4);
  guest.refresh();
  await assert.rejects(stale);
  assert.equal(writes.filter(m => m.type === 'SPACE_MOVE').length, 2);
  guest.close();
  await assert.rejects(guest.move(current, 1, 2));
});

test('v2 keeps empty zones, uses world coordinates, pins the invite and refuses partial replacement of a zone', async () => {
  const { readFileSync } = await import('node:fs');
  const { pages } = JSON.parse(readFileSync(new URL('../../../../fixtures/stage7/catalog-zones-v2.json', import.meta.url)));
  const requests = [], results = [];
  const reader = catalogReader(b => requests.push(parse(b)), value => results.push(value), undefined, 'space-network');
  reader.refresh();
  reader.read(frame({ ...pages[0], space_id: 'wrong-room' }));
  assert.deepEqual(requests.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
  for (const page of pages) {
    assert.equal(results.length, 0);
    reader.read(frame(page));
    if (page.next) assert.deepEqual(requests.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2,
      revision: page.revision, offset: page.next, access_generation: '7' });
  }
  assert.deepEqual(results[0].zones, pages.flatMap(p => p.zones));
  assert.deepEqual(results[0].items, pages[2].items);
  const revision = String(BigInt(pages[0].revision) + 1n);
  reader.read(frame({ type: 'SPACE_CATALOG_CHANGED', base: pages[0].revision, revision,
    replacement: { ...pages[2].items[0], zone_id: undefined, item_revision: '5' } }));
  assert.equal(results.length, 1);
  assert.deepEqual(requests.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
  reader.read(frame({ ...pages[0], next: undefined, revision, zones: [] }));
  assert.deepEqual(results[1].zones, []);
  assert.equal(results[0].zones.length, 2);
});

test('v2 pause and revoke during pagination close the channel and ignore late pages', async t => {
  const { readFileSync } = await import('node:fs');
  const { pages } = JSON.parse(readFileSync(new URL('../../../../fixtures/stage7/catalog-zones-v2.json', import.meta.url)));
  for (const reason of ['SPACE_PAUSED', 'SPACE_PEER_REVOKED']) {
    const bus = new EventEmitter();
    const outgoing = on(bus, 'join');
    const socket = { send: raw => bus.emit('join', JSON.parse(raw)), close() {} };
    const incoming = msg => socket.onmessage({ data: JSON.stringify(msg) });
    const peer = { close() {} }, events = [];
    const guest = connectSpaceGuest('https://dd.denbych.com/space/space-network?i=demo#' + randomBytes(32).toString('base64url'),
      'Guest', '0000', e => events.push(e), () => peer, () => socket);
    t.after(guest.close);
    incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
    const { deviceId } = (await outgoing.next()).value[0];
    incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
    incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role: 'viewer', organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
    const channel = { label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
      readyState: 'open', send() {}, close() { this.closed = true; } };
    peer.ondatachannel({ channel });
    channel.onmessage({ data: frame(pages[0]) });
    incoming({ type: reason, peerId: deviceId });
    assert.equal(channel.closed, true);
    for (const page of pages.slice(1)) channel.onmessage({ data: frame(page) });
    assert.equal(events.at(-1).type, 'ended');
    assert.ok(!events.some(e => e.type === 'catalog'));
  }
});

test('v2 generation can advance without a catalog edit, but cannot roll back across draft retries', () => {
  const requests = [], results = [];
  const reader = catalogReader(b => requests.push(parse(b)), value => results.push(value), undefined, 'space-network');
  const header = { catalog_version: 2, space_id: 'space-network', zones: [], items: [] };
  reader.refresh();
  reader.read(frame({ ...header, next: 1, access_generation: '7' }));
  reader.read(frame({ ...header, next: 2, access_generation: '8' }));
  assert.equal(requests.at(-1).access_generation, '8');
  reader.read(frame({ ...header, revision: '9007199254740994', access_generation: '7' }));
  assert.equal(results.length, 0);
  assert.deepEqual(requests.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
  reader.read(frame({ ...header, access_generation: '7' }));
  assert.equal(results.length, 0);
  reader.read(frame({ ...header, access_generation: '8' }));
  assert.equal(results[0].access_generation, '8');
});
