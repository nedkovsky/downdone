import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import {
  connectCursorGuest, createCursorGuest, createCursorHost, cursorColor, decodeCursor, smoothCursor,
} from '../public/assets/space-cursor.js';

const encode = o => new TextEncoder().encode(JSON.stringify(o));
const fixtures = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/space-cursor-vectors.json', import.meta.url)));
for (const { label, frame, guestValid, hostValid } of fixtures) {
  assert.equal(!!decodeCursor(encode(frame), false), guestValid, label);
  assert.equal(!!decodeCursor(encode(frame), true), hostValid, label);
}
assert.equal(decodeCursor(new Uint8Array([0xff]), true), null);
assert.equal(decodeCursor(new Uint8Array(1025), false), null);
assert.equal(cursorColor('a'), 4);
const a = { x: 1, y: 10 }, b = { x: 5, y: -2 };
assert.deepEqual(smoothCursor(a, b, 0), a);
assert.ok(Math.abs(smoothCursor(a, b, 60).x - (5 - 4 / Math.E)) < 1e-8);
console.log('PASS cursor wire vectors, color and smoothing');

let time = 0, counter = 0;
const jobs = new Map();
const clock = {
  now: () => time,
  schedule(fn, ms) { jobs.set(++counter, { fn, at: time + ms }); return counter; },
  cancel(id) { jobs.delete(id); },
};
function advance(ms) {
  time += ms;
  for (const [id, job] of jobs) if (job.at <= time) {
    jobs.delete(id);
    job.fn();
  }
}
const host = createCursorHost(clock);
const received = [];
const current = () => true;
const viewer = createCursorGuest({
  selfId: 'reader', role: 'viewer', current, send: assert.fail, onCursor: frame => received.push(frame),
}, clock);
const reader = host.attach({ peerId: 'reader', name: 'Reader', role: 'viewer', current, send: viewer.receive });
let admitted = true;
const member = { peerId: 'a', name: 'Настя', role: 'member', current: () => admitted, send: assert.fail };
const writer = host.attach(member);
const point = { type: 'SPACE_CURSOR', v: 1, seq: 1, x: -3, y: 2 };
assert.equal(reader.receive(encode(point)), false);
assert.equal(viewer.publish(0, 0), false);
assert.equal(writer.receive(encode({ ...point, peer_id: 'victim' })), false);
assert.ok(writer.receive(encode(point)));
assert.deepEqual(received[0], { ...point, name: 'Настя', peer_id: 'a', color: 4, epoch: 2 });
assert.equal(writer.receive(encode(point)), false);
for (let i = 2; i <= 500; i++) writer.receive(encode({ ...point, seq: i, y: i }));
assert.equal(jobs.size, 2);
advance(49);
assert.equal(received.length, 1);
advance(1);
assert.equal(received.length, 2);
assert.equal(received[1].y, 500);
assert.equal(writer.receive(encode({ ...point, seq: 400 })), false);
advance(3000);
assert.equal(received.at(-1).hide, true);
assert.equal(jobs.size, 0);
assert.equal(viewer.receive(encode(received[1])), false);
writer.receive(encode({ ...point, seq: 501 }));
writer.receive(encode({ ...point, seq: 502 }));
admitted = false;
advance(50);
assert.equal(received.at(-1).seq, 501);
assert.equal(writer.receive(encode({ ...point, seq: 503 })), false);
writer.close();
assert.ok(received.at(-1).hide);
admitted = true;
const next = host.attach(member);
assert.equal(writer.receive(encode({ ...point, seq: 504 })), false);
assert.ok(next.receive(encode(point)));
assert.equal(received.at(-1).epoch, 3);
assert.equal(viewer.receive(encode({ ...received[0], seq: 505 })), false);
advance(50);
assert.ok(next.receive(encode({ ...point, seq: Number.MAX_SAFE_INTEGER })));
const lastPoint = received.at(-1);
assert.equal(lastPoint.seq, Number.MAX_SAFE_INTEGER);
next.close();
assert.ok(received.at(-1).hide);
assert.equal(viewer.receive(encode(received.at(-1))), false);
assert.equal(viewer.receive(encode(lastPoint)), false);
assert.equal(jobs.size, 0);
const local = host.attach({ peerId: 'org', name: 'Host', role: 'organizer', current, send: assert.fail });
assert.ok(local.publish(1, 2));
assert.equal(received.at(-1).peer_id, 'org');
assert.ok(local.hide());
advance(50);
assert.ok(received.at(-1).hide);
host.close();
viewer.close();
assert.equal(local.publish(3, 4), false);
assert.equal(jobs.size, 0);
console.log('PASS cursor role, relay, coalescing, TTL, stale packets and revocation');

const channels = [], outgoing = [], events = [];
const pc = {
  createDataChannel(label, options) {
    assert.equal(label, 'downdone-space-cursor-v1');
    assert.deepEqual(options, { ordered: false, maxRetransmits: 0 });
    const dc = {
      readyState: 'open', bufferedAmount: 0,
      send(bytes) { outgoing.push(decodeCursor(bytes, false)); },
      close() { this.readyState = 'closed'; },
    };
    channels.push(dc);
    return dc;
  },
};
const session = connectCursorGuest({ pc, selfId: 'member', role: 'member', spaceId: 'room', current,
  onCursor: e => events.push(e) });
const catalog = { space_id: 'room', catalog_version: 2, access_generation: '9', cursor_version: 1 };
for (const changes of [{ space_id: 'other' }, { cursor_version: undefined }, { cursor_version: true }, { catalog_version: 1 }]) {
  session.sync({ ...catalog, ...changes });
  assert.equal(session.publish(1, 2), false);
}
assert.equal(channels.length, 0);
session.sync(catalog);
session.sync(catalog);
assert.equal(channels.length, 1);
assert.equal(session.publish(Infinity, 2), false);
assert.ok(session.publish(-3, 2));
assert.deepEqual(outgoing, [point]);
const stale = channels[0].onmessage;
stale({ data: encode(received[0]).buffer });
assert.deepEqual(events, [received[0]]);
session.hide();
session.sync({ ...catalog, access_generation: '10' });
assert.equal(channels.length, 1);
assert.equal(channels[0].readyState, 'open');
assert.ok(events.at(-1).hide);
stale({ data: encode(received[0]).buffer });
assert.equal(events.length, 2);
channels[0].onerror();
assert.equal(session.publish(0, 0), false);
session.close();
assert.equal(outgoing.length, 1);
console.log('PASS cursor DCEP negotiation, generation and isolated failure');
