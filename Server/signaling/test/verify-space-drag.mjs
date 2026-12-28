import assert from 'node:assert/strict';
import { createDragHost } from '../public/assets/space-drag.js';

const card = (id, parent = '') => ({ kind: 'card', id, parent });
const zone = id => ({ kind: 'zone', id, parent: '' });
const host = createDragHost();
const child = card('c', 'z');
const begin = (binding, target, now = 0n) => host.begin(binding, true, target, 'v', now).value;
assert.equal(host.begin('viewer', false, child, 'v', 0n).value, null);
assert.equal(host.begin('A', true, child, '', 0n).value, null);
assert.equal(begin('', child), null);
assert.equal(begin('A', card('')), null);
assert.equal(begin('A', zone('')), null);
assert.equal(begin('A', { ...zone('z'), parent: 'p' }), null);
const input = { ...child };
const a = begin('A', input);
input.id = 'mutated';
assert.deepEqual(a.target, child);
assert.throws(() => { a.target.id = 'mutated'; }, TypeError);
assert.equal(begin('A', card('other')), null);
assert.equal(begin('B', card('c', 'different')), null);
assert.equal(begin('B', zone('z')), null);
const b = begin('B', card('sibling', 'z'));
assert.ok(b);
assert.deepEqual(host.cancel('A'), [a]);
assert.deepEqual(host.cancel('A'), []);
assert.equal(begin('C', zone('z')), null);
assert.equal(host.lease('A'), null);
assert.deepEqual(host.lease('B'), b);
assert.equal(host.occupied(card('sibling', 'z')), true);
assert.equal(host.occupied(zone('z')), true);
assert.equal(host.occupied(child), false);
assert.deepEqual(host.clear(), [b]);
assert.equal(host.lease('B'), null);
assert.equal(host.occupied(zone('z')), false);
const z = begin('Z', zone('z'));
assert.ok(z.token > b.token);
assert.equal(begin('A', child), null);
assert.equal(host.occupied(child), true);
assert.ok(begin('A', card('z')));
assert.equal(host.clear().length, 2);
assert.equal(host.occupied(child), false);
console.log('PASS drag permissions, immutable identity, independent siblings, zone locks and cancellation');

const first = begin('A', child);
const moved = host.preview('A', first.token, 5, -1e7, 1e7, 1999n);
assert.deepEqual(moved.preview, { x: -1e7, y: 1e7 });
assert.equal(moved.deadline, 3999n);
assert.equal(host.preview('B', first.token, 6, 1, 1, 2000n), null);
assert.equal(host.preview('A', a.token, 6, 1, 1, 2000n), null);
for (const seq of [0, 3, 5, 5.5, 2 ** 53]) {
  assert.equal(host.preview('A', first.token, seq, 1, 1, 2000n), null);
}
for (const x of [NaN, Infinity, -10000001, '0']) {
  assert.equal(host.preview('A', first.token, 6, x, 1, 2000n), null);
}
assert.equal(host.nextDeadline, 3999n);
assert.deepEqual(host.expire(3998n), []);
assert.equal(host.preview('A', first.token, 6, 1, 1, 3999n), null);
const takeover = host.begin('B', true, child, 'v', 3999n);
assert.deepEqual(takeover.expired, [moved]);
const second = takeover.value;
for (const binding of ['A', 'B']) {
  assert.deepEqual(host.finish(binding, first.token, child, 'v', 1, 1, 4000n), { released: null, value: null });
}
const last = host.preview('B', second.token, Number.MAX_SAFE_INTEGER, 1, 1, 4001n);
assert.ok(last);
const finish = () => host.finish('B', second.token, child, 'v', 3.5, 6, 4002n);
assert.deepEqual(finish(), { released: last, value: { grant: last, x: 3.5, y: 6 } });
assert.deepEqual(finish(), { released: null, value: null });
assert.equal(host.nextDeadline, null);
console.log('PASS drag renewal, dropped previews, strict expiry, late release and one final position');

for (const [target, version, x] of [
  [child, 'changed', 1], [card('c'), 'v', 1], [zone('c'), 'v', 1], [null, null, 1], [child, 'v', Infinity],
]) {
  const grant = begin('A', child, 5000n);
  assert.deepEqual(host.finish('A', grant.token, target, version, x, 0, 5000n), { released: grant, value: null });
  assert.equal(host.nextDeadline, null);
}
const late = begin('A', child, 5000n);
assert.deepEqual(host.finish('A', late.token, child, 'v', 0, 0, 7000n), { released: late, value: null });
for (let i = 0; i < 32; i++) assert.ok(begin(String(i), card(String(i)), 7000n));
assert.equal(begin('overflow', child, 7000n), null);
assert.equal(host.expire(9000n).length, 32);
const max = (1n << 64n) - 1n;
const edge = begin('A', child, max - 2000n);
assert.equal(edge.deadline, max);
assert.equal(host.preview('A', edge.token, 1, 0, 0, max - 1999n), null);
assert.equal(begin('B', card('other'), max - 1999n), null);
assert.deepEqual(host.expire(max), [edge]);
assert.throws(() => host.expire(max + 1n), RangeError);
console.log('PASS drag rollback on conflict, deletion, bad endpoint and timeout, 32 grants and UInt64 bounds');
