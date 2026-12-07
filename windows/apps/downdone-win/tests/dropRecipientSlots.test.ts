import test from 'node:test';
import assert from 'node:assert/strict';
import { updateDropRecipientSlots } from '../src/utils/dropRecipientSlots.ts';
import type { DropRecipientInfo, DropRecipientSlot } from '../src/utils/dropRecipientSlots.ts';

const info = (id: string, name = id.toUpperCase()): DropRecipientInfo => ({ id, name, kind: id === 'mobile' ? 'phone' : 'computer' });
const make = (ids: string[]) => updateDropRecipientSlots([], ids.map((id) => info(id)), false);
const layout = (slots: DropRecipientSlot[]) => slots.map((slot) => (slot.isGhost ? `~${slot.info.id}` : slot.info.id));

test('initial devices keep connection order', () => {
  assert.deepEqual(layout(make(['a', 'b', 'c'])), ['a', 'b', 'c']);
});

test('disconnect outside a drag closes the gap in order', () => {
  const slots = updateDropRecipientSlots(make(['a', 'b', 'c']), [info('c'), info('a')], false);
  assert.deepEqual(layout(slots), ['a', 'c']);
});

test('new device is appended at the end', () => {
  const slots = updateDropRecipientSlots(make(['a', 'b']), [info('d'), info('a'), info('b')], false);
  assert.deepEqual(layout(slots), ['a', 'b', 'd']);
});

test('disconnect during a drag keeps a ghost with its last name', () => {
  const slots = updateDropRecipientSlots(make(['a', 'b', 'c']), [info('a'), info('c')], true);
  assert.deepEqual(layout(slots), ['a', '~b', 'c']);
  assert.equal(slots[1].info.name, 'B');
});

test('new device during a drag takes the first ghost slot, then appends', () => {
  let slots = updateDropRecipientSlots(make(['a', 'b', 'c', 'd']), [info('a'), info('d')], true);
  assert.deepEqual(layout(slots), ['a', '~b', '~c', 'd']);
  slots = updateDropRecipientSlots(slots, [info('a'), info('d'), info('e')], true);
  assert.deepEqual(layout(slots), ['a', 'e', '~c', 'd']);
  slots = updateDropRecipientSlots(slots, ['a', 'd', 'e', 'f', 'g'].map((id) => info(id)), true);
  assert.deepEqual(layout(slots), ['a', 'e', 'f', 'd', 'g']);
});

test('reconnect during a drag revives its own ghost', () => {
  let slots = updateDropRecipientSlots(make(['a', 'b', 'c']), [info('a'), info('c')], true);
  slots = updateDropRecipientSlots(slots, [info('a'), info('b'), info('c')], true);
  assert.deepEqual(layout(slots), ['a', 'b', 'c']);
});

test('ending the drag removes ghosts and closes the gaps', () => {
  let slots = updateDropRecipientSlots(make(['a', 'b', 'c']), [info('c')], true);
  assert.deepEqual(layout(slots), ['~a', '~b', 'c']);
  slots = updateDropRecipientSlots(slots, [info('c')], false);
  assert.deepEqual(layout(slots), ['c']);
  assert.deepEqual(updateDropRecipientSlots(slots, [], false), []);
});

test('rename updates the tile in place and unchanged input keeps identity', () => {
  const slots = make(['a', 'b']);
  assert.equal(updateDropRecipientSlots(slots, [info('a'), info('b')], false), slots);
  const renamed = updateDropRecipientSlots(slots, [info('a'), info('b', 'Office PC')], false);
  assert.deepEqual(layout(renamed), ['a', 'b']);
  assert.equal(renamed[1].info.name, 'Office PC');
});
