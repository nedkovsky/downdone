import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash, webcrypto } from 'node:crypto';
import { bindCardMove } from '../public/assets/space-app.js';
import {
  buildSpaceJoin, buildSpaceMove, canMoveCard, canonicalOperationBytes,
} from '../public/assets/space-join.js';

const fixture = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/space-fixtures.json', import.meta.url)));
const verify = async (raw, sig, bytes) => {
  const key = await webcrypto.subtle.importKey('raw', Buffer.from(raw, 'base64url'),
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
  return webcrypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, key, Buffer.from(sig, 'base64url'), bytes);
};

for (const op of fixture.operations) {
  const member = fixture.members.find(entry => entry.device_id === op.author_device_id);
  assert(await verify(member.public_key_b64, op.signature_b64, await canonicalOperationBytes(op)));
}

const original = fixture.snapshot_page.items.find(entry => entry.kind === 'note');
const pos = original.board_position;
const item = Object.freeze({
  item_id: original.item_id, board_x: pos.x, board_y: pos.y,
  board_width: pos.width, board_height: pos.height, board_z_index: pos.z_index,
  item_revision: String(original.revision), access_generation: String(fixture.snapshot_page.space.access_generation),
});
const join = await buildSpaceJoin({
  spaceId: original.space_id, inviteId: 'test-invite', secretB64: Buffer.alloc(32).toString('base64url'),
  nonce: 'challenge', displayName: 'Member', pin: '0042',
});
assert(canMoveCard('member', item));
assert(!canMoveCard('viewer', item));
for (const bad of [{ zone_id: 'zone' }, { deleted: true }, { board_x: Infinity }, { board_z_index: 1.5 },
                   { item_id: 'bad|id' }, { access_generation: '18446744073709551616' }, { item_revision: '0,"a":1' }]) {
  await assert.rejects(buildSpaceMove(join, 'member', { ...item, ...bad }, 0, 1));
}
await assert.rejects(buildSpaceMove(join, 'viewer', item, 0, 1));
await assert.rejects(buildSpaceMove(join, 'member', item, NaN, 1));
const { id, frame } = await buildSpaceMove(join, 'member', item, -21, 123.25);
assert(frame.length <= 4096);
const envelope = JSON.parse(new TextDecoder().decode(frame));
assert.equal(envelope.type, 'SPACE_MOVE');
const op = JSON.parse(envelope.operation);
assert.equal(op.op_id, id);
assert.equal(op.space_id, original.space_id);
assert.equal(op.author_device_id, join.deviceId);
assert.equal(op.target_item_id, original.item_id);
assert.equal(op.action, 'move_item');
assert.equal(op.sequence, undefined);
assert.equal(op.base_item_revision, original.revision);
assert.equal(op.access_generation, fixture.snapshot_page.space.access_generation);
assert.deepEqual(JSON.parse(op.payload_json), { board_position: { ...pos, x: -21, y: 123.25 } });
const hash = createHash('sha256').update(op.payload_json).digest('hex');
const signed = Buffer.from('DownDone-Space-Op-v1\0' + [id, original.space_id, join.deviceId, original.revision,
  'move_item', original.item_id, item.access_generation, op.created_at_ms, hash].join('|'));
assert(await verify(join.publicKeyB64, op.signature_b64, signed));
const large = await buildSpaceMove(join, 'member', { ...item, item_revision: '9007199254740993' }, 10, 11);
assert.match(JSON.parse(new TextDecoder().decode(large.frame)).operation, /"base_item_revision":9007199254740993,/);

const handle = Object.assign(new EventTarget(), {
  dataset: {}, classList: { add() {} }, focus() {}, setPointerCapture(id) { this.pointer = id; },
  hasPointerCapture(id) { return this.pointer === id; }, releasePointerCapture() { this.pointer = null; },
});
const card = { style: {} };
const board = { scrollLeft: 10, scrollTop: 5 };
const moves = [];
bindCardMove(handle, card, board, item, (...args) => moves.push(args));
const emit = (type, attrs) => handle.dispatchEvent(Object.assign(new Event(type), attrs));
const down = () => emit('pointerdown', { button: 0, pointerId: 1, isPrimary: true, clientX: 1, clientY: 7 });
down();
emit('pointermove', { pointerId: 1, clientX: 20, clientY: 10 });
assert.equal(card.style.transform, 'translate(19px, 3px)');
assert.equal(moves.length, 0);
emit('keydown', { key: 'Escape' });
assert.equal(card.style.transform, '');
emit('pointerup', { pointerId: 1, clientX: 20, clientY: 10 });
assert.equal(moves.length, 0);
down();
emit('pointercancel', { pointerId: 1 });
assert.equal(moves.length, 0);
down();
board.scrollLeft += 10;
emit('pointerup', { pointerId: 1, clientX: 20, clientY: 10 });
assert.equal(card.style.transform, '');
emit('keydown', { key: 'ArrowDown' });
emit('keydown', { key: 'ArrowLeft', shiftKey: true });
assert.deepEqual(moves, [
  [item, pos.x + 29, pos.y + 3], [item, pos.x, pos.y + 1], [item, pos.x - 10, pos.y],
]);
console.log('PASS  Signed browser moves, canonical fixture signatures, membership, pointer and keyboard gestures');

// The same reader is used by the web data channel and the Windows adapter.
const { createCatalogReader } = await import('../public/assets/space-catalog.js');
const { pages } = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/catalog-zones-v2.json', import.meta.url)));
const encode = page => new TextEncoder().encode(JSON.stringify(page)).buffer;
const collect = () => {
  const requests = [], snapshots = [];
  const reader = createCatalogReader(b => requests.push(JSON.parse(new TextDecoder().decode(b))),
    catalog => snapshots.push(catalog), 'space-network');
  reader.refresh();
  return { reader, requests, snapshots };
};
{
  const { reader, snapshots, requests } = collect();
  for (const page of pages) {
    assert.equal(snapshots.length, 0);
    reader.read(encode(page));
  }
  assert.equal(requests[2].access_generation, '7');
  assert.equal(requests[2].offset, 2);
  assert.equal(snapshots[0].revision, '9007199254740993');
  assert.deepEqual(snapshots[0].zones, pages.flatMap(p => p.zones));
  assert.deepEqual(snapshots[0].items, pages[2].items);
  reader.refresh();
  reader.read(encode(pages[0]));
  const revision = '9007199254740994';
  reader.read(encode({ type: 'SPACE_CATALOG_CHANGED', revision }));
  reader.read(encode(pages[1]));
  reader.read(encode(pages[2]));
  assert.equal(snapshots.length, 1);
  assert.deepEqual(requests.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
  reader.read(encode({ ...pages[0], next: undefined, revision }));
  assert.deepEqual(snapshots[1].zones, pages[0].zones);
  assert.deepEqual(snapshots[1].items, []);
}
for (const patch of [
  { offset: 2 }, { next: 1 }, { next: 40001 }, { revision: '18446744073709551616' },
  { revision: '9007199254740994' }, { access_generation: '8' }, { space_id: 'another-room' },
  { zones: pages[0].zones }, { zones: [{ ...pages[1].zones[0], board_width: 0 }] },
  { zones: [{ ...pages[1].zones[0], revision: '18446744073709551616' }] },
  { zones: [], items: [{ ...pages[2].items[0], zone_id: 'missing' }], next: undefined },
  { catalog_version: undefined, zones: undefined, space_id: undefined, access_generation: undefined },
  { extra: '🎥'.repeat(16384) },
]) {
  const { reader, snapshots, requests } = collect();
  reader.read(encode(pages[0]));
  reader.read(encode({ ...pages[1], ...patch }));
  assert.equal(snapshots.length, 0);
  assert.deepEqual(requests.at(-1), { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });
  for (const page of pages) reader.read(encode(page));
  assert.equal(snapshots.length, 1);
}
{
  const { reader, snapshots } = collect();
  const bad = encode({ ...pages[0], offset: 10 });
  for (let i = 0; i < 3; i++) reader.read(bad);
  assert.throws(() => reader.read(bad));
  assert.equal(snapshots.length, 0);
}
console.log('PASS catalog v2: atomic pagination, retries, empty zones, cursor and revision checks');
