import test from 'node:test';
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { EventEmitter, on } from 'node:events';
import { catalogReader, connectSpaceGuest, type GuestChannelEvent } from '../src/p2p/spaceGuestChannel.ts';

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

test('catalogReader tracks zone_commands_version strictly across pages and single-card replacements', () => {
  const toBuf = (obj: unknown) => {
    const bytes = new TextEncoder().encode(JSON.stringify(obj));
    return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  };
  const v2Base = {
    type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, space_id: 'space-zone',
    revision: '10', access_generation: '7', offset: 0,
    space: { title: 'Zones', preferred_view: 'board' }, zones: [],
    items: [{
      item_id: 'c1', author_device_id: 'host', kind: 'note', title: 'Card',
      item_revision: '1', access_generation: '7',
      board_x: 0, board_y: 0, board_width: 120, board_height: 80, board_z_index: 1,
    }],
  };
  for (const badFlag of [undefined, '1', true, 2, 0, null, {}]) {
    const out: SpaceCatalog[] = [];
    const r = catalogReader(() => {}, s => out.push(s), undefined, 'space-zone');
    r.refresh();
    r.read(toBuf({ ...v2Base, ...(badFlag === undefined ? {} : { zone_commands_version: badFlag }) }));
    assert.equal(out.length, 1);
    assert.equal(out[0].zone_commands_version, undefined);
    assert.equal(r.canSendZoneCommands(), false);
  }
  const mixedOut: SpaceCatalog[] = [];
  const mixed = catalogReader(() => {}, s => mixedOut.push(s), undefined, 'space-zone');
  mixed.refresh();
  mixed.read(toBuf({ ...v2Base, next: 1, zone_commands_version: 1 }));
  assert.equal(mixed.canSendZoneCommands(), false);
  mixed.read(toBuf({ ...v2Base, offset: 1, items: [] }));
  assert.equal(mixedOut.length, 1);
  assert.equal(mixed.canSendZoneCommands(), false);

  const okOut: SpaceCatalog[] = [];
  const ok = catalogReader(() => {}, s => okOut.push(s), undefined, 'space-zone');
  ok.refresh();
  ok.read(toBuf({ ...v2Base, next: 1, zone_commands_version: 1 }));
  assert.equal(ok.canSendZoneCommands(), false);
  ok.read(toBuf({ ...v2Base, offset: 1, items: [], zone_commands_version: 1 }));
  assert.equal(okOut[0].zone_commands_version, 1);
  assert.equal(ok.canSendZoneCommands(), true);
  ok.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
    replacement: { ...v2Base.items[0], item_revision: '2', title: 'Updated' },
  }));
  assert.equal(okOut[1].zone_commands_version, 1);
  assert.equal(ok.canSendZoneCommands(), true);
  ok.refresh();
  assert.equal(ok.canSendZoneCommands(), false);
  assert.equal(ok.currentCatalog(), undefined);
  ok.read(toBuf({ ...v2Base, revision: '12', offset: 0 }));
  assert.equal(ok.canSendZoneCommands(), false);

  // Invalid SPACE_ZONE_RESULT frames are ignored without closing/throwing.
  const zResults: unknown[] = [];
  const zr = catalogReader(() => {}, () => {}, undefined, 'space-zone', 65536, res => zResults.push(res));
  zr.read(toBuf({ type: 'SPACE_ZONE_RESULT', id: 'op-1', status: 'applied' }));
  zr.read(toBuf({ type: 'SPACE_ZONE_RESULT', id: 'op-1', status: 'denied', revision: '5' }));
  zr.read(toBuf({ type: 'SPACE_ZONE_RESULT', id: 'op-1', status: 'applied', revision: 5 }));
  zr.read(toBuf({ type: 'SPACE_ZONE_RESULT', id: 'op-1', status: 'applied', revision: '5', pad: 'x'.repeat(520) }));
  assert.equal(zResults.length, 0);
  zr.read(toBuf({ type: 'SPACE_ZONE_RESULT', id: 'op-1', status: 'denied' }));
  zr.read(toBuf({ type: 'SPACE_ZONE_RESULT', id: 'op-2', status: 'duplicate', revision: '18446744073709551615' }));
  assert.deepEqual(zResults, [
    { id: 'op-1', status: 'denied' },
    { id: 'op-2', status: 'duplicate', revision: '18446744073709551615' },
  ]);
});

test('Windows guest signs and sends all 8 zone actions, verifies signatures above 2^53, handles races/retry/revoke',
  { timeout: 10000 }, async t => {
    const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
    const toBuf = (obj: unknown) => {
      const bytes = new TextEncoder().encode(JSON.stringify(obj));
      return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    };
    const makeGuest = async (role: 'member' | 'viewer' = 'member', maxMessageSize = 65536, zoneTimeoutMs = 150) => {
      const events: GuestChannelEvent[] = [];
      const writes: Array<Record<string, unknown>> = [];
      const rawFrames: Uint8Array[] = [];
      const bus = new EventEmitter();
      const outgoing = on(bus, 'join');
      const socket = { send: (raw: string) => bus.emit('join', JSON.parse(raw)), close() {} };
      const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void }).onmessage({ data: JSON.stringify(msg) });
      const peer = { sctp: { maxMessageSize }, close() {}, ondatachannel: (_e: unknown) => {} };
      const channel = {
        label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
        readyState: 'open', binaryType: '',
        onopen: () => {}, onmessage: (_e: { data: ArrayBuffer }) => {}, onclose: () => {}, onerror: () => {},
        close() { this.readyState = 'closed'; },
        send(data: Uint8Array) {
          rawFrames.push(new Uint8Array(data));
          writes.push(parse(data));
        },
      };
      const guest = connectSpaceGuest(
        'https://dd.denbych.com/space/space-zwin?i=demo#' + randomBytes(32).toString('base64url'),
        'WinGuest', '0023', e => events.push(e),
        () => peer as unknown as RTCPeerConnection,
        () => socket as unknown as WebSocket,
        { zoneTimeoutMs, zoneSyncFallbackMs: 20 },
      );
      t.after(guest.close);
      incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
      const { deviceId, publicKeyB64 } = (await outgoing.next()).value[0];
      incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
      incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role, organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
      peer.ondatachannel({ channel });
      const publish = (rev: string, gen = '18446744073709551615', extra: Record<string, unknown> = {}) => {
        channel.onmessage({
          data: toBuf({
            type: 'SPACE_CATALOG_SNAPSHOT',
            catalog_version: 2,
            zone_commands_version: 1,
            space_id: 'space-zwin',
            revision: rev,
            access_generation: gen,
            offset: 0,
            space: { title: 'Zones', preferred_view: 'board' },
            zones: [
              { zone_id: 'z-a', title: 'Alpha', revision: '9007199254740993', board_x: 0, board_y: 0, board_width: 400, board_height: 300, board_z_index: 1 },
              { zone_id: 'z-b', title: 'Beta', revision: '5', board_x: 500, board_y: 0, board_width: 400, board_height: 300, board_z_index: 2 },
            ],
            items: [
              { item_id: 'i-free', author_device_id: 'host', kind: 'note', title: 'Free', item_revision: '0', access_generation: gen, board_x: 10, board_y: 10, board_width: 100, board_height: 60, board_z_index: 3 },
              { item_id: 'i-in-a', author_device_id: 'host', kind: 'note', title: 'In A', zone_id: 'z-a', item_revision: '9007199254740995', access_generation: gen, board_x: 20, board_y: 20, board_width: 100, board_height: 60, board_z_index: 4 },
            ],
            ...extra,
          }),
        });
      };
      const notifyAndPublish = (rev: string, gen = '18446744073709551615') => {
        channel.onmessage({ data: toBuf({ type: 'SPACE_CATALOG_CHANGED', revision: rev }) });
        publish(rev, gen);
      };
      return { guest, events, writes, rawFrames, channel, incoming, deviceId, publicKeyB64, publish, notifyAndPublish };
    };

    const g = await makeGuest('member');
    assert.equal(g.guest.canSendZoneCommands(), false);
    g.publish('10');
    assert.equal(g.guest.canSendZoneCommands(), true);
    const key = await crypto.subtle.importKey('raw', Buffer.from(g.publicKeyB64, 'base64url'),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);

    const actions = [
      { action: 'create_zone' as const, zone_id: 'z-c', title: 'Gamma', board_position: { x: 0, y: 400, width: 200, height: 150, z_index: 5 } },
      { action: 'rename_zone' as const, zone_id: 'z-a', title: 'Alpha 2' },
      { action: 'move_zone' as const, zone_id: 'z-a', world_origin: { x: -12.5, y: 34.25 } },
      { action: 'put_item_in_zone' as const, item_id: 'i-free', target_zone_id: 'z-a' },
      { action: 'transfer_item_zone' as const, item_id: 'i-in-a', source_zone_id: 'z-a', target_zone_id: 'z-b' },
      { action: 'extract_item_from_zone' as const, item_id: 'i-in-a', source_zone_id: 'z-a' },
      { action: 'move_canvas_item' as const, item_id: 'i-in-a', target_world_origin: { x: 55, y: 66 } },
      { action: 'dissolve_zone' as const, zone_id: 'z-b' },
    ];
    const catalogEvent = g.events.find(
      (e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog',
    );
    assert.ok(catalogEvent);
    const free = catalogEvent.catalog.items[0];
    // Bad coordinate error releases guard immediately.
    await assert.rejects(() => g.guest.move(free, Infinity, 20));
    assert.equal(g.guest.canSendZoneCommands(), true);
    // Active SPACE_MOVE (signing + pending) blocks canSendZoneCommands and sendZoneCommand.
    const move = g.guest.move(free, 14, 20);
    await assert.rejects(() => g.guest.sendZoneCommand(actions[0]));
    const moveId = await move;
    assert.equal(g.guest.canSendZoneCommands(), false);
    await assert.rejects(() => g.guest.sendZoneCommand(actions[0]));
    g.channel.onmessage({ data: toBuf({ type: 'SPACE_MOVE_RESULT', id: moveId, status: 'applied' }) });
    assert.equal(g.guest.canSendZoneCommands(), true);
    let rev = 10n;
    for (const cmd of actions) {
      rev += 1n;
      const before = g.writes.length;
      const promise = g.guest.sendZoneCommand(cmd);
      if (cmd === actions[0]) await assert.rejects(g.guest.move(free, 14, 20));
      assert.equal(g.guest.canSendZoneCommands(), false);
      while (g.writes.length === before) await new Promise(r => setTimeout(r, 1));
      const msg = g.writes.at(-1)!;
      assert.equal(msg.type, 'SPACE_ZONE_COMMAND');
      const rawOp = msg.operation as string;
      const op = JSON.parse(rawOp);
      assert.equal(op.action, cmd.action);
      assert.equal(op.space_id, 'space-zwin');
      assert.equal(op.author_device_id, g.deviceId);
      assert.ok(!('sequence' in op));
      assert.match(rawOp, /"access_generation":18446744073709551615/);
      const isZoneLevel = ['create_zone', 'rename_zone', 'move_zone', 'dissolve_zone'].includes(cmd.action);
      assert.equal('target_item_id' in op, !isZoneLevel);
      const baseDigits = (/"base_item_revision":(0|[1-9]\d{0,19})/.exec(rawOp) ?? [])[1];
      const genDigits = (/"access_generation":(0|[1-9]\d{0,19})/.exec(rawOp) ?? [])[1];
      const canonical = await canonicalOperationBytes({
        ...op, base_item_revision: baseDigits, access_generation: genDigits,
      });
      assert.ok(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key,
        Buffer.from(op.signature_b64, 'base64url'), canonical));
      // Foreign / malformed results are ignored.
      g.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id: 'foreign', status: 'applied', revision: String(rev) }) });
      g.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied' }) });
      g.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied', revision: String(rev) }) });
      g.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(rev) }) });
      g.notifyAndPublish(String(rev));
      const out = await promise;
      assert.equal(out.status, 'applied');
      assert.equal(out.revision, String(rev));
      assert.equal(out.synced, true);
    }

    // Foreign rename denied without revision, conflict without auto-retry, timeout, revoke -> unknown.
    {
      const before = g.writes.length;
      const p = g.guest.sendZoneCommand({ action: 'rename_zone', zone_id: 'z-a', title: 'Other' });
      while (g.writes.length === before) await new Promise(r => setTimeout(r, 1));
      const id = JSON.parse(g.writes.at(-1)!.operation as string).op_id;
      g.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id, status: 'denied' }) });
      const out = await p;
      assert.equal(out.status, 'denied');
      assert.equal(out.revision, undefined);
      assert.equal(out.synced, true);
    }
    {
      const before = g.writes.length;
      const p = g.guest.sendZoneCommand({ action: 'move_zone', zone_id: 'z-a', world_origin: { x: 1, y: 2 } });
      while (g.writes.length === before) await new Promise(r => setTimeout(r, 1));
      const id = JSON.parse(g.writes.at(-1)!.operation as string).op_id;
      g.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id, status: 'conflict', revision: '99' }) });
      const out = await p;
      assert.equal(out.status, 'conflict');
      assert.equal(out.revision, '99');
      assert.equal(out.synced, false);
      assert.deepEqual(g.writes.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
      g.publish('99');
    }
    // Timeout releases zone guard and retryZoneCommand blocks move while pending.
    {
      const timed = await makeGuest('member', 65536, 30);
      timed.publish('10');
      const cat = timed.events.find(
        (e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog',
      );
      assert.ok(cat);
      const card = cat.catalog.items[0];
      const p = timed.guest.sendZoneCommand({ action: 'move_zone', zone_id: 'z-a', world_origin: { x: 2, y: 3 } });
      await assert.rejects(() => timed.guest.move(card, 1, 2));
      const timedOut = await p;
      assert.equal(timedOut.status, 'timeout');
      timed.publish('10');
      assert.equal(timed.guest.canSendZoneCommands(), true);

      // retryZoneCommand pending also blocks move() until reply arrives.
      const before = timed.writes.length;
      const retryPromise = timed.guest.retryZoneCommand(timedOut.prepared);
      while (timed.writes.length === before) await new Promise(r => setTimeout(r, 1));
      await assert.rejects(() => timed.guest.move(card, 1, 2));
      timed.channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id: timedOut.prepared.id, status: 'denied' }) });
      const retryOut = await retryPromise;
      assert.equal(retryOut.status, 'denied');
      assert.equal(timed.guest.canSendZoneCommands(), true);

      // Active move() also blocks retryZoneCommand().
      const latestCatalog = timed.events.filter(
        (e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog',
      ).at(-1)!;
      const freshCard = latestCatalog.catalog.items[0];
      const mvId = await timed.guest.move(freshCard, 4, 5);
      await assert.rejects(() => timed.guest.retryZoneCommand(timedOut.prepared));
      timed.channel.onmessage({ data: toBuf({ type: 'SPACE_MOVE_RESULT', id: mvId, status: 'applied' }) });
      assert.equal(timed.guest.canSendZoneCommands(), true);

      // Bad zone command error releases guard so move() works.
      await assert.rejects(() => timed.guest.sendZoneCommand({ action: 'dissolve_zone', zone_id: 'missing' }));
      const mv2 = await timed.guest.move(freshCard, 6, 7);
      timed.channel.onmessage({ data: toBuf({ type: 'SPACE_MOVE_RESULT', id: mv2, status: 'applied' }) });
      assert.equal(timed.guest.canSendZoneCommands(), true);
    }

    // Revoke before ACK produces unknown and rejects retry on a new temporary guest session.
    {
      const before = g.writes.length;
      const p = g.guest.sendZoneCommand({ action: 'dissolve_zone', zone_id: 'z-a' });
      while (g.writes.length === before) await new Promise(r => setTimeout(r, 1));
      g.incoming({ type: 'SPACE_PEER_REVOKED', peerId: g.deviceId });
      const out = await p;
      assert.equal(out.status, 'unknown');
      assert.equal(out.synced, false);
      const second = await makeGuest('member');
      second.publish('99');
      await assert.rejects(() => second.guest.retryZoneCommand(out.prepared));
    }

    // Viewer and small SCTP limit reject sending.
    const viewer = await makeGuest('viewer');
    viewer.publish('1');
    assert.equal(viewer.guest.canSendZoneCommands(), false);
    await assert.rejects(() => viewer.guest.sendZoneCommand({ action: 'dissolve_zone', zone_id: 'z-a' }));

    const tiny = await makeGuest('member', 80);
    tiny.publish('1');
    await assert.rejects(() => tiny.guest.sendZoneCommand({ action: 'dissolve_zone', zone_id: 'z-a' }));
  });

test('zone_delta v1 vectors apply atomically on Windows catalogReader and cancel 50 ms ACK timer',
  { timeout: 5000 }, async t => {
    const { readFileSync } = await import('node:fs');
    const dv = JSON.parse(readFileSync(new URL('../../../../fixtures/stage7/zone-delta-vectors.json', import.meta.url), 'utf8'));
    const toBuf = (o: unknown) => new TextEncoder().encode(JSON.stringify(o)).buffer;
    const decode = (b: unknown) => JSON.parse(new TextDecoder().decode(b as Uint8Array));

    const load = (reader: ReturnType<typeof catalogReader>, base: typeof dv.fallback_base_snapshot) => {
      const pages: Record<string, unknown>[] = [];
      let offset = 0;
      while (offset < base.zones.length) {
        const chunk = base.zones.slice(offset, offset + 200);
        const nextOffset = offset + chunk.length;
        pages.push({
          type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: base.zone_commands_version,
          space_id: dv.space_id, revision: base.revision, access_generation: base.access_generation,
          space: base.space, offset, zones: chunk, items: [],
          ...(nextOffset < base.zones.length + base.items.length ? { next: nextOffset } : {}),
        });
        offset = nextOffset;
      }
      let itemIdx = 0;
      while (itemIdx < base.items.length) {
        const chunk = base.items.slice(itemIdx, itemIdx + 200);
        const nextOffset = offset + chunk.length;
        pages.push({
          type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: base.zone_commands_version,
          space_id: dv.space_id, revision: base.revision, access_generation: base.access_generation,
          space: base.space, offset, zones: [], items: chunk,
          ...(itemIdx + chunk.length < base.items.length ? { next: nextOffset } : {}),
        });
        offset = nextOffset;
        itemIdx += chunk.length;
      }
      reader.refresh();
      for (const p of pages) reader.read(toBuf(p));
    };

    for (const vec of dv.valid) {
      if (vec.generated_child_count) continue; // covered in full in verify-space-zone-commands.mjs & Swift; test fixed + fallback below
      const reqs: unknown[] = [];
      const pubs: ReturnType<typeof reader.currentCatalog>[] = [];
      const reader = catalogReader(b => reqs.push(decode(b)), s => pubs.push(s), undefined, dv.space_id);
      load(reader, vec.base_snapshot);
      const reqBefore = reqs.length;
      for (const ch of vec.changes) reader.read(toBuf(ch));
      assert.equal(reqs.length, reqBefore, vec.name);
      assert.equal(pubs.at(-1)?.revision, vec.expected_revision, vec.name);
      assert.deepEqual(pubs.at(-1)?.zones, vec.expected_zones, vec.name);
      assert.equal(reader.canSendZoneCommands(), true, vec.name);
    }

    for (const fc of dv.fallback_cases) {
      const reqs: unknown[] = [];
      const pubs: ReturnType<typeof reader.currentCatalog>[] = [];
      const reader = catalogReader(b => reqs.push(decode(b)), s => pubs.push(s), undefined, dv.space_id);
      load(reader, dv.fallback_base_snapshot);
      const reqBefore = reqs.length;
      const pubBefore = pubs.length;
      reader.read(toBuf(fc.change));
      assert.equal(pubs.length, pubBefore, fc.name);
      assert.equal(reqs.length, reqBefore + (fc.expect_refresh ? 1 : 0), fc.name);
    }

    // Live connectSpaceGuest: move_zone + SPACE_ZONE_RESULT + zone_delta keeps 0 SPACE_SYNC_REQUEST even after 110 ms.
    const events: GuestChannelEvent[] = [];
    const writes: Record<string, unknown>[] = [];
    const bus = new EventEmitter();
    const outgoing = on(bus, 'join');
    const socket = { send: (raw: string) => bus.emit('join', JSON.parse(raw)), close() {} };
    const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void }).onmessage({ data: JSON.stringify(msg) });
    const cursorWrites: Record<string, unknown>[] = [];
    const cursor = {
      readyState: 'open', bufferedAmount: 0,
      send(bytes: Uint8Array) { cursorWrites.push(decode(bytes)); },
      close() { this.readyState = 'closed'; },
      onmessage: (_e: { data: ArrayBuffer }) => {}, onerror() {},
    };
    let opened = 0;
    const peer = {
      close() {}, ondatachannel: (_e: { channel: unknown }) => {},
      createDataChannel(label: string, config: RTCDataChannelInit) {
        opened++;
        assert.equal(label, 'downdone-space-cursor-v1');
        assert.deepEqual(config, { ordered: false, maxRetransmits: 0 });
        return cursor;
      },
    };
    const channel = {
      label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
      readyState: 'open', binaryType: '',
      close() { this.readyState = 'closed'; },
      send(data: Uint8Array) { writes.push(decode(data)); },
      onmessage: (_e: { data: ArrayBuffer }) => {},
    };
    const guest = connectSpaceGuest('https://dd.denbych.com/space/space-delta-vectors?i=test#' + randomBytes(32).toString('base64url'),
      'Guest', '0023', e => events.push(e), () => peer as unknown as RTCPeerConnection, () => socket as unknown as WebSocket);
    t.after(guest.close);
    incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
    const { deviceId } = (await outgoing.next()).value[0];
    incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
    incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role: 'member', organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
    peer.ondatachannel({ channel });
    const base = dv.fallback_base_snapshot;
    assert.equal(opened, 0);
    assert.equal(guest.publishCursor(1, 2), false);
    channel.onmessage({ data: toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
      cursor_version: 1, space_id: dv.space_id, revision: base.revision, access_generation: base.access_generation,
      space: base.space, offset: 0, zones: base.zones, items: base.items,
    }) });
    assert.equal(opened, 1);
    assert.equal(guest.publishCursor(12, -3.5), true);
    assert.deepEqual(cursorWrites, [{ type: 'SPACE_CURSOR', v: 1, seq: 1, x: 12, y: -3.5 }]);
    const relayed = { type: 'SPACE_CURSOR', v: 1, seq: 2, epoch: 1, peer_id: 'host', name: 'Owner', color: 1, x: 15, y: -12 };
    cursor.onmessage({ data: toBuf(relayed) });
    cursor.onmessage({ data: toBuf(relayed) });
    assert.deepEqual(events.filter(e => e.type === 'cursor'), [{ type: 'cursor', cursor: relayed }]);
    assert.equal(writes.some(w => w.type === 'SPACE_CURSOR'), false);
    const syncBefore = writes.filter(w => w.type === 'SPACE_SYNC_REQUEST').length;
    const p = guest.sendZoneCommand({ action: 'move_zone', zone_id: 'z-a', world_origin: { x: 25, y: -35 } });
    while (!writes.some(w => w.type === 'SPACE_ZONE_COMMAND')) await new Promise(r => setTimeout(r, 1));
    const cmd = writes.find(w => w.type === 'SPACE_ZONE_COMMAND')!;
    const id = JSON.parse(cmd.operation as string).op_id;
    channel.onmessage({ data: toBuf({ type: 'SPACE_ZONE_RESULT', id, status: 'applied', revision: '11' }) });
    channel.onmessage({ data: toBuf({
      type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
      zone_delta: {
        version: 1, kind: 'move_zone', access_generation: '7', zone_id: 'z-a',
        base_zone_revision: '2', zone_revision: '3', board_x: 25, board_y: -35,
        items: [{ item_id: 'a-1', board_x: 45, board_y: -15 }, { item_id: 'a-2', board_x: 165, board_y: -15 }],
      },
    }) });
    const out = await p;
    assert.equal(out.status, 'applied');
    assert.equal(out.synced, true);
    await new Promise(r => setTimeout(r, 110));
    assert.equal(writes.filter(w => w.type === 'SPACE_SYNC_REQUEST').length, syncBefore);
    assert.equal(opened, 1);
    assert.ok(guest.hideCursor());
    cursor.onerror();
    assert.equal(guest.publishCursor(1, 2), false);
    assert.ok(guest.canSendZoneCommands());
    assert.equal(channel.readyState, 'open');
  });

test('Windows connectSpaceGuest drag: legacy hosts, pagination, large text page, single channel and subscribe',
  { timeout: 5000 }, async t => {
    const toBuf = (o: unknown) => new TextEncoder().encode(JSON.stringify(o)).buffer;
    const decode = (b: unknown) => JSON.parse(new TextDecoder().decode(b as Uint8Array));
    const setup = async (role: 'member' | 'viewer' = 'member', room = 'space-drag-win') => {
      const events: GuestChannelEvent[] = [];
      const controlWrites: Array<Record<string, unknown>> = [];
      const cursorWrites: Array<Record<string, unknown>> = [];
      const bus = new EventEmitter();
      const outgoing = on(bus, 'join');
      const socket = { send: (raw: string) => bus.emit('join', JSON.parse(raw)), close() {} };
      const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void })
        .onmessage({ data: JSON.stringify(msg) });
      const cursor = {
        readyState: 'open', bufferedAmount: 0,
        send(bytes: Uint8Array) { cursorWrites.push(decode(bytes)); },
        close() { this.readyState = 'closed'; },
        onmessage: (_e: { data: ArrayBuffer }) => {}, onclose() {}, onerror() {},
      };
      let cursorChannels = 0;
      const peer = {
        sctp: { maxMessageSize: 65536 },
        close() {},
        ondatachannel: (_e: { channel: unknown }) => {},
        createDataChannel(label: string, config: RTCDataChannelInit) {
          cursorChannels += 1;
          assert.equal(label, 'downdone-space-cursor-v1');
          assert.deepEqual(config, { ordered: false, maxRetransmits: 0 });
          return cursor;
        },
      };
      const channel = {
        label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
        readyState: 'open', binaryType: '',
        close() { this.readyState = 'closed'; },
        send(data: Uint8Array) { controlWrites.push(decode(data)); },
        onmessage: (_e: { data: ArrayBuffer }) => {}, onclose() {}, onerror() {},
      };
      const guest = connectSpaceGuest(
        `https://dd.denbych.com/space/${room}?i=test#${randomBytes(32).toString('base64url')}`,
        'WinDrag', '0023', e => events.push(e),
        () => peer as unknown as RTCPeerConnection,
        () => socket as unknown as WebSocket,
        { dragClock: { now: () => 1000 } },
      );
      t.after(guest.close);
      incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
      const { deviceId, publicKeyB64 } = (await outgoing.next()).value[0];
      incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
      incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role, organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
      peer.ondatachannel({ channel });
      return {
        guest, events, controlWrites, cursorWrites, cursor, channel,
        deviceId, publicKeyB64, cursorChannels: () => cursorChannels,
      };
    };
    const looseCard = (gen = '7', rev = '5', extra: Record<string, unknown> = {}) => ({
      item_id: 'loose-1', author_device_id: 'host', kind: 'note', title: 'LooseNote',
      note_text: 'Body', item_revision: rev, access_generation: gen,
      board_x: 500, board_y: 100, board_width: 200, board_height: 100, board_z_index: 3,
      ...extra,
    });
    const basePage = (overrides: Record<string, unknown> = {}) => ({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, cursor_version: 1, drag_version: 1,
      space_id: 'space-drag-win', revision: '10', access_generation: '7',
      space: { title: 'DragRoom', preferred_view: 'board' }, offset: 0,
      zones: [], items: [looseCard()], ...overrides,
    });

    // Legacy / incompatible hosts send zero subscriptions and open zero drag channels.
    for (const patch of [
      { drag_version: undefined },
      { cursor_version: undefined, drag_version: 1 },
      { drag_version: '1' },
      { drag_version: true },
      { drag_version: 2 },
    ]) {
      const s = await setup('member');
      s.channel.onmessage({ data: toBuf(basePage(patch)) });
      assert.equal(s.guest.dragSubscribed(), false);
      assert.equal(s.controlWrites.some(w => w.type === 'SPACE_DRAG_SUBSCRIBE'), false);
      const item = (s.events.at(-1) as Extract<GuestChannelEvent, { type: 'catalog' }>).catalog.items[0];
      assert.equal(s.guest.beginDrag(item), false);
      assert.equal(s.guest.previewDrag('1', 10, 20), false);
      assert.equal(s.guest.cancelDrag('1'), false);
      await assert.rejects(() => s.guest.finishDrag(item, 10, 20, '1'));
      s.guest.close();
    }

    // Legacy v1 catalog sends zero cursor channels and zero drag subscriptions.
    {
      const s = await setup('member');
      s.channel.onmessage({ data: toBuf({
        type: 'SPACE_CATALOG_SNAPSHOT', revision: '1', offset: 0,
        space: { title: 'Legacy', preferred_view: 'list' }, items: [{ item_id: 'legacy-1' }],
        cursor_version: 1, drag_version: 1,
      }) });
      assert.equal(s.cursorChannels(), 0);
      assert.equal(s.controlWrites.some(w => w.type === 'SPACE_DRAG_SUBSCRIBE'), false);
      assert.equal(s.guest.dragSubscribed(), false);
      s.guest.close();
    }

    // Multi-page snapshot missing drag_version on second page stays unsubscribed.
    {
      const s = await setup('member');
      s.channel.onmessage({ data: toBuf(basePage({ items: [], next: 1 })) });
      assert.equal(s.cursorChannels(), 0);
      assert.equal(s.guest.dragSubscribed(), false);
      s.channel.onmessage({ data: toBuf(basePage({ offset: 1, drag_version: undefined })) });
      assert.equal(s.cursorChannels(), 1);
      assert.equal(s.controlWrites.some(w => w.type === 'SPACE_DRAG_SUBSCRIBE'), false);
      assert.equal(s.guest.dragSubscribed(), false);
      s.guest.close();
    }

    // Complete 2-page snapshot + large page containing literal "SPACE_DRAG_EVENT" text + repeat refresh.
    {
      const s = await setup('member');
      const textWithProtocolNames = 'Doc mentions SPACE_DRAG_EVENT and SPACE_DRAG_PREVIEW ' + 'x'.repeat(2400);
      s.channel.onmessage({ data: toBuf(basePage({ items: [], next: 1 })) });
      assert.equal(s.cursorChannels(), 0);
      assert.equal(s.controlWrites.filter(w => w.type === 'SPACE_DRAG_SUBSCRIBE').length, 0);
      s.channel.onmessage({ data: toBuf(basePage({
        offset: 1,
        items: [looseCard('7', '5', { note_text: textWithProtocolNames })],
      })) });
      assert.equal(s.cursorChannels(), 1);
      assert.equal(s.controlWrites.filter(w => w.type === 'SPACE_DRAG_SUBSCRIBE').length, 1);
      assert.equal(s.guest.dragSubscribed(), true);
      const published = s.events.filter((e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog').at(-1)!;
      assert.equal(published.catalog.items[0].note_text, textWithProtocolNames);
      assert.equal(published.catalog.drag_version, 1);

      // Oversized SPACE_DRAG_EVENT (> 1024 B) is intercepted before reader.read without ending the session.
      s.channel.onmessage({ data: toBuf({
        type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'loose-1', peer_id: 'other', token: '9', pad: 'p'.repeat(1200),
      }) });
      assert.equal(s.events.some(e => e.type === 'ended'), false);
      assert.equal(s.guest.activeDrags().length, 0);

      // Repeat catalog refresh & replacement in same generation keep 1 channel and 1 subscribe.
      s.channel.onmessage({ data: toBuf({
        type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
        replacement: looseCard('7', '6', { board_x: 515, board_y: 105 }),
      }) });
      s.guest.refresh();
      s.channel.onmessage({ data: toBuf(basePage({ revision: '11', items: [looseCard('7', '6', { board_x: 515, board_y: 105 })] })) });
      assert.equal(s.cursorChannels(), 1);
      assert.equal(s.controlWrites.filter(w => w.type === 'SPACE_DRAG_SUBSCRIBE').length, 1);
    }
  });

test('Windows connectSpaceGuest drag: member + viewer protocol, Swift contract, rollback, disconnect and async sign races',
  { timeout: 10000 }, async t => {
    const { createDragHost } = await import('../../../../Server/signaling/public/assets/space-drag.js');
    const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
    const toBuf = (o: unknown) => new TextEncoder().encode(JSON.stringify(o)).buffer;
    const decode = (b: unknown) => JSON.parse(new TextDecoder().decode(b as Uint8Array));
    const hostArbiter = createDragHost();
    let hostTime = 1000n;

    const makePeer = async (role: 'member' | 'viewer', moveTimeoutMs = 10000) => {
      let clockNow = 1000;
      const events: GuestChannelEvent[] = [];
      const controlWrites: Array<Record<string, unknown>> = [];
      const cursorWrites: Array<Record<string, unknown>> = [];
      const bus = new EventEmitter();
      const outgoing = on(bus, 'join');
      const socket = { send: (raw: string) => bus.emit('join', JSON.parse(raw)), close() {} };
      const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void })
        .onmessage({ data: JSON.stringify(msg) });
      const cursor = {
        readyState: 'open', bufferedAmount: 0,
        send(bytes: Uint8Array) { cursorWrites.push(decode(bytes)); },
        close() { this.readyState = 'closed'; },
        onmessage: (_e: { data: ArrayBuffer }) => {}, onclose() {}, onerror() {},
      };
      let cursorChannels = 0;
      const peer = {
        sctp: { maxMessageSize: 65536 },
        close() {},
        ondatachannel: (_e: { channel: unknown }) => {},
        createDataChannel(label: string, config: RTCDataChannelInit) {
          cursorChannels += 1;
          assert.equal(label, 'downdone-space-cursor-v1');
          assert.deepEqual(config, { ordered: false, maxRetransmits: 0 });
          return cursor;
        },
      };
      const channel = {
        label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
        readyState: 'open', binaryType: '',
        close() { this.readyState = 'closed'; },
        send(data: Uint8Array) { controlWrites.push(decode(data)); },
        onmessage: (_e: { data: ArrayBuffer }) => {}, onclose() {}, onerror() {},
      };
      const guest = connectSpaceGuest(
        'https://dd.denbych.com/space/space-drag-e2e?i=test#' + randomBytes(32).toString('base64url'),
        role === 'member' ? 'WinMember' : 'WinViewer', '0023', e => events.push(e),
        () => peer as unknown as RTCPeerConnection,
        () => socket as unknown as WebSocket,
        { moveTimeoutMs, dragClock: { now: () => clockNow } },
      );
      t.after(guest.close);
      incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
      const { deviceId, publicKeyB64 } = (await outgoing.next()).value[0];
      incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
      incoming({ type: 'SPACE_ADMITTED', peerId: deviceId, role, organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
      peer.ondatachannel({ channel });
      let firstSnapshot = true;
      const publish = (rev: string, gen: string, looseX = 500, looseY = 100, looseRev = '9007199254740993') => {
        if (!firstSnapshot) {
          channel.onmessage({ data: toBuf({ type: 'SPACE_CATALOG_CHANGED', revision: rev }) });
        }
        firstSnapshot = false;
        channel.onmessage({ data: toBuf({
          type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
          cursor_version: 1, drag_version: 1, space_id: 'space-drag-e2e', revision: rev, access_generation: gen,
          space: { title: 'DragE2E', preferred_view: 'board' }, offset: 0,
          zones: [{ zone_id: 'z-1', title: 'Zone', revision: '1', board_x: 100, board_y: 100, board_width: 300, board_height: 200, board_z_index: 1 }],
          items: [
            Object.freeze({
              item_id: 'loose-1', author_device_id: 'host', kind: 'note', title: 'LooseNote',
              item_revision: looseRev, access_generation: gen,
              board_x: looseX, board_y: looseY, board_width: 200, board_height: 100, board_z_index: 3,
            }),
            Object.freeze({
              item_id: 'child-1', author_device_id: 'host', kind: 'note', title: 'ChildNote', zone_id: 'z-1',
              item_revision: '2', access_generation: gen,
              board_x: 120, board_y: 130, board_width: 180, board_height: 90, board_z_index: 4,
            }),
          ],
        }) });
      };
      publish('10', '7');
      const catalog = () => events.filter((e): e is Extract<GuestChannelEvent, { type: 'catalog' }> => e.type === 'catalog').at(-1)!.catalog;
      return {
        guest, events, controlWrites, cursorWrites, cursor, channel, peer, incoming,
        deviceId, publicKeyB64, publish, catalog,
        cursorChannels: () => cursorChannels,
        advanceClock: (ms: number) => { clockNow += ms; },
        latestLoose: () => catalog().items[0],
        latestChild: () => catalog().items[1],
      };
    };

    const member = await makePeer('member');
    const viewer = await makePeer('viewer');
    const emitEvent = (payload: Record<string, unknown>, targets = [member, viewer]) => {
      for (const p of targets) p.channel.onmessage({ data: toBuf({ type: 'SPACE_DRAG_EVENT', ...payload }) });
    };
    const emitPreview = (payload: Record<string, unknown>, targets = [member, viewer]) => {
      for (const p of targets) p.cursor.onmessage({ data: toBuf({ type: 'SPACE_DRAG_PREVIEW', ...payload }) });
    };

    // Viewer cannot begin/preview/cancel/finish, but observes events & rollback.
    assert.equal(viewer.guest.dragSubscribed(), true);
    assert.equal(viewer.guest.beginDrag(viewer.latestLoose()), false);
    assert.equal(viewer.guest.previewDrag('1', 10, 20), false);
    assert.equal(viewer.guest.cancelDrag('1'), false);
    await assert.rejects(() => viewer.guest.finishDrag(viewer.latestLoose(), 10, 20, '1'));

    // Member rejects zone / child card / stale revision / missing token.
    assert.equal(member.guest.beginDrag(member.latestChild()), false);
    assert.equal(member.guest.beginDrag(member.catalog().zones[0] as unknown as Record<string, unknown> & { item_id: string }), false);
    assert.equal(member.guest.beginDrag({ ...member.latestLoose(), item_revision: '1' }), false);
    await assert.rejects(() => member.guest.finishDrag(member.latestLoose(), 520, 120, ''));
    await assert.rejects(() => member.guest.finishDrag(member.latestLoose(), 520, 120, '0'));
    await assert.rejects(() => member.guest.finishDrag(member.latestLoose(), 520, 120, '01'));
    await assert.rejects(() => member.guest.finishDrag(member.latestLoose(), 520, 120, '9007199254740992'));
    assert.equal(member.controlWrites.some(w => w.type === 'SPACE_MOVE'), false);

    // Rejected/stale channel events are ignored and do not close the session.
    const staleChannel = {
      label: 'downdone-space-v1', ordered: true, maxRetransmits: null, maxPacketLifeTime: null,
      readyState: 'open', close() { this.closed = true; }, send() {},
      onmessage: (_e: { data: ArrayBuffer }) => {}, onclose() {}, onerror() {},
    };
    member.peer.ondatachannel({ channel: staleChannel });
    assert.equal(staleChannel.closed, true);
    staleChannel.onclose();
    staleChannel.onerror();
    assert.equal(member.events.some(e => e.type === 'ended'), false);

    // Member begins drag -> host grants; remote contention denied; preview throttled at 50 ms & ±1e7 & bufferedAmount.
    assert.equal(member.guest.beginDrag(member.latestLoose()), true);
    assert.deepEqual(member.controlWrites.at(-1), {
      type: 'SPACE_DRAG_BEGIN', item_id: 'loose-1', revision: '9007199254740993',
    });
    const grant1 = hostArbiter.begin('win-m', true, { kind: 'card', id: 'loose-1', parent: '' }, '9007199254740993', hostTime).value!;
    const tok1 = String(grant1.token);
    emitEvent({ status: 'granted', item_id: 'loose-1', peer_id: member.deviceId, token: tok1 });
    assert.equal(member.guest.activeDrags().length, 1);
    assert.equal(viewer.guest.activeDrags().length, 1);

    // Denied response from host contention does not drop the existing active drag.
    emitEvent({ status: 'denied', item_id: 'loose-1', peer_id: member.deviceId, token: '0' }, [member]);
    assert.equal(member.guest.activeDrags().length, 1);

    const syncsBefore = member.controlWrites.filter(w => w.type === 'SPACE_SYNC_REQUEST').length;
    assert.equal(member.guest.previewDrag(tok1, 10000001, 0), false);
    member.cursor.bufferedAmount = 4096;
    assert.equal(member.guest.previewDrag(tok1, 510, 110), false);
    member.cursor.bufferedAmount = 0;
    assert.equal(member.guest.previewDrag(tok1, 510.5, 112.25), true);
    member.advanceClock(49);
    assert.equal(member.guest.previewDrag(tok1, 520, 120), false);
    member.advanceClock(1);
    assert.equal(member.guest.previewDrag(tok1, 530.25, -18.5), true);
    assert.equal(member.cursorWrites.length, 2);
    assert.deepEqual(member.cursorWrites[1], { type: 'SPACE_DRAG_PREVIEW', token: tok1, seq: '2', x: '530.25', y: '-18.5' });
    assert.equal(member.latestLoose().board_x, 500);
    assert.deepEqual(member.guest.dragPosition('loose-1'), {
      x: 530.25, y: -18.5, dragging: true, token: tok1, peer_id: member.deviceId,
    });
    // Viewer sees seq gap (dropped #1), rejects duplicate/older, rolls back on release.
    emitPreview({ token: tok1, seq: '2', x: '530.25', y: '-18.5' }, [viewer]);
    emitPreview({ token: tok1, seq: '2', x: '1', y: '2' }, [viewer]);
    emitPreview({ token: tok1, seq: '1', x: '1', y: '2' }, [viewer]);
    assert.deepEqual(viewer.guest.dragPosition('loose-1'), {
      x: 530.25, y: -18.5, dragging: true, token: tok1, peer_id: member.deviceId,
    });
    assert.equal(member.controlWrites.filter(w => w.type === 'SPACE_SYNC_REQUEST').length, syncsBefore);

    // Cancel -> released + rollback + late preview cannot resurrect.
    assert.equal(member.guest.cancelDrag('999'), false);
    assert.equal(member.guest.cancelDrag(tok1), true);
    assert.deepEqual(member.controlWrites.at(-1), { type: 'SPACE_DRAG_CANCEL', token: tok1 });
    hostArbiter.cancel('win-m');
    emitEvent({ status: 'released', item_id: 'loose-1', peer_id: member.deviceId, token: tok1 });
    assert.deepEqual(viewer.guest.dragPosition('loose-1'), {
      x: 500, y: 100, dragging: false, token: null, peer_id: null,
    });
    emitPreview({ token: tok1, seq: '5', x: '999', y: '999' }, [viewer]);
    assert.equal(viewer.guest.activeDrags().length, 0);
    assert.equal(viewer.guest.dragPosition('loose-1')?.x, 500);

    // Expired/released token late finish sends drag_token, host denies, guest does NOT retry without token.
    const movesBeforeLate = member.controlWrites.filter(w => w.type === 'SPACE_MOVE').length;
    const lateId = await member.guest.finishDrag(member.latestLoose(), 600, 200, tok1);
    assert.equal(member.controlWrites.filter(w => w.type === 'SPACE_MOVE').length, movesBeforeLate + 1);
    assert.equal(member.controlWrites.at(-1)!.drag_token, tok1);
    member.channel.onmessage({ data: toBuf({ type: 'SPACE_MOVE_RESULT', id: lateId, status: 'denied' }) });
    assert.deepEqual(member.events.at(-1), { type: 'moveResult', id: lateId, status: 'denied' });
    assert.equal(member.controlWrites.filter(w => w.type === 'SPACE_MOVE').length, movesBeforeLate + 1);
    assert.deepEqual(member.controlWrites.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
    member.publish('10', '7');

    // Lost preview followed by single signed finishDrag verified against Swift contract + createDragHost.
    hostTime += 100n;
    const grant2 = hostArbiter.begin('win-m', true, { kind: 'card', id: 'loose-1', parent: '' }, '9007199254740993', hostTime).value!;
    const tok2 = String(grant2.token);
    emitEvent({ status: 'granted', item_id: 'loose-1', peer_id: member.deviceId, token: tok2 });
    member.advanceClock(100);
    assert.equal(member.guest.previewDrag(tok2, 650, 75), true); // suppose this frame is lost on wire
    const movesBeforeCommit = member.controlWrites.filter(w => w.type === 'SPACE_MOVE').length;
    const finishPromise = member.guest.finishDrag(member.latestLoose(), 777.25, -44.5, tok2);
    // Mutual exclusion while signing.
    await assert.rejects(() => member.guest.move(member.latestLoose(), 1, 2));
    await assert.rejects(() => member.guest.sendZoneCommand({ action: 'rename_zone', zone_id: 'z-1', title: 'X' }));
    const commitId = await finishPromise;
    // Mutual exclusion while pending ACK.
    await assert.rejects(() => member.guest.move(member.latestLoose(), 1, 2));
    await assert.rejects(() => member.guest.sendZoneCommand({ action: 'rename_zone', zone_id: 'z-1', title: 'X' }));
    assert.equal(member.controlWrites.filter(w => w.type === 'SPACE_MOVE').length, movesBeforeCommit + 1);
    const env = member.controlWrites.at(-1)!;
    assert.equal(env.type, 'SPACE_MOVE');
    assert.equal(env.drag_token, tok2);
    const rawOp = env.operation as string;
    assert.match(rawOp, /"base_item_revision":9007199254740993,"access_generation":7}/);
    const op = JSON.parse(rawOp);
    assert.equal(op.op_id, commitId);
    assert.equal('drag_token' in op, false);
    assert.equal('sequence' in op, false);
    assert.deepEqual(JSON.parse(op.payload_json), {
      board_position: { x: 777.25, y: -44.5, width: 200, height: 100, z_index: 3 },
    });
    const pub = await crypto.subtle.importKey('raw', Buffer.from(member.publicKeyB64, 'base64url'),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
    const canonical = await canonicalOperationBytes({
      ...op, base_item_revision: '9007199254740993', access_generation: '7',
    });
    assert.equal(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, pub,
      Buffer.from(op.signature_b64, 'base64url'), canonical), true);
    const arbiterResult = hostArbiter.finish('win-m', Number(env.drag_token),
      { kind: 'card', id: op.target_item_id, parent: '' }, '9007199254740993', 777.25, -44.5, hostTime + 50n);
    assert.ok(arbiterResult.value);
    assert.equal(arbiterResult.value.x, 777.25);
    assert.equal(arbiterResult.value.y, -44.5);
    emitEvent({ status: 'released', item_id: 'loose-1', peer_id: member.deviceId, token: tok2 });
    member.channel.onmessage({ data: toBuf({ type: 'SPACE_MOVE_RESULT', id: commitId, status: 'applied' }) });
    member.publish('11', '7', 777.25, -44.5, '9007199254740994');
    viewer.publish('11', '7', 777.25, -44.5, '9007199254740994');
    assert.equal(member.guest.dragPosition('loose-1')?.x, 777.25);
    assert.equal(viewer.guest.dragPosition('loose-1')?.y, -44.5);

    // Normal move without token still works after drag finishes.
    const plainId = await member.guest.move(member.latestLoose(), 800, 50);
    assert.equal('drag_token' in member.controlWrites.at(-1)!, false);
    member.channel.onmessage({ data: toBuf({ type: 'SPACE_MOVE_RESULT', id: plainId, status: 'applied' }) });
    member.publish('12', '7', 800, 50, '9007199254740995');

    // Generation bump clears active drags, emits released, rolls back, re-subscribes once.
    const subsBeforeGen = member.controlWrites.filter(w => w.type === 'SPACE_DRAG_SUBSCRIBE').length;
    emitEvent({ status: 'granted', item_id: 'loose-1', peer_id: 'other', token: '50' });
    emitPreview({ token: '50', seq: '1', x: '222', y: '333' });
    assert.equal(member.guest.dragPosition('loose-1')?.x, 222);
    member.publish('13', '8', 800, 50, '9007199254740995');
    assert.equal(member.guest.activeDrags().length, 0);
    assert.equal(member.guest.dragPosition('loose-1')?.x, 800);
    assert.equal(member.controlWrites.filter(w => w.type === 'SPACE_DRAG_SUBSCRIBE').length, subsBeforeGen + 1);
    emitPreview({ token: '50', seq: '2', x: '444', y: '555' }, [member]);
    assert.equal(member.guest.activeDrags().length, 0);

    // Cursor channel failure clears drags while keeping reliable catalog & move/zone commands working.
    emitEvent({ status: 'granted', item_id: 'loose-1', peer_id: 'other', token: '51' }, [member]);
    emitPreview({ token: '51', seq: '1', x: '111', y: '222' }, [member]);
    assert.equal(member.guest.activeDrags().length, 1);
    member.cursor.onerror();
    assert.equal(member.guest.activeDrags().length, 0);
    assert.equal(member.guest.dragSubscribed(), false);
    assert.equal(member.guest.dragPosition('loose-1')?.x, 800);
    assert.equal(member.channel.readyState, 'open');
    assert.equal(member.guest.canSendZoneCommands(), true);
    assert.equal(member.cursorChannels(), 1);

    // Disconnect during async finishDrag signing sends zero SPACE_MOVE frames.
    {
      const race = await makePeer('member');
      emitEvent({ status: 'granted', item_id: 'loose-1', peer_id: race.deviceId, token: '60' }, [race]);
      const origSign = crypto.subtle.sign.bind(crypto.subtle);
      let releaseSign!: () => void;
      const gate = new Promise<void>(resolve => { releaseSign = resolve; });
      const signStarted = new Promise<void>(resolve => {
        crypto.subtle.sign = (async (...args: Parameters<typeof crypto.subtle.sign>) => {
          resolve();
          await gate;
          return origSign(...args);
        }) as typeof crypto.subtle.sign;
      });
      try {
        const p = race.guest.finishDrag(race.latestLoose(), 12, 34, '60');
        await signStarted;
        race.incoming({ type: 'SPACE_PEER_REVOKED', peerId: race.deviceId });
        releaseSign();
        await assert.rejects(p);
        assert.equal(race.controlWrites.some(w => w.type === 'SPACE_MOVE'), false);
        assert.equal(race.guest.activeDrags().length, 0);
        assert.equal(race.guest.dragPosition('loose-1'), null);
      } finally {
        crypto.subtle.sign = origSign;
      }
    }

    const foreign = { ...member.latestLoose(), space_id: 'another-room' };
    assert.equal(member.guest.dragPosition(foreign), null);
    assert.equal(member.guest.dragPosition({ ...member.latestLoose(), item_id: 'removed' }), null);

    // Either a new item revision or a new access generation invalidates an in-flight signature.
    for (const changeGeneration of [false, true]) {
      const race = await makePeer('member');
      assert.equal(race.guest.beginDrag({ ...race.latestLoose(), space_id: 'another-room' }), false);
      emitEvent({ status: 'granted', item_id: 'loose-1', peer_id: race.deviceId, token: '70' }, [race]);
      const origSign = crypto.subtle.sign.bind(crypto.subtle);
      let releaseSign!: () => void;
      const gate = new Promise<void>(resolve => { releaseSign = resolve; });
      const signStarted = new Promise<void>(resolve => {
        crypto.subtle.sign = (async (...args: Parameters<typeof crypto.subtle.sign>) => {
          resolve();
          await gate;
          return origSign(...args);
        }) as typeof crypto.subtle.sign;
      });
      try {
        const p = race.guest.finishDrag(race.latestLoose(), 12, 34, '70');
        await signStarted;
        if (changeGeneration) race.publish('11', '8');
        else race.publish('11', '7', 501, 101, '9007199254740994');
        releaseSign();
        await assert.rejects(p);
        assert.equal(race.controlWrites.some(w => w.type === 'SPACE_MOVE'), false);
      } finally {
        crypto.subtle.sign = origSign;
      }
    }
  });
