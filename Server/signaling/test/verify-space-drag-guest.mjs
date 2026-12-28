import assert from 'node:assert/strict';
import { createHash, webcrypto } from 'node:crypto';
import { createCatalogReader } from '../public/assets/space-catalog.js';
import { connectCursorGuest, decodeCursor } from '../public/assets/space-cursor.js';
import {
  createDragGuest,
  decodeDragEvent,
  decodeDragPreview,
  isDragEventFrame,
  isDragPreviewFrame,
} from '../public/assets/space-drag.js';
import {
  buildSpaceJoin,
  buildSpaceMove,
  canonicalOperationBytes,
} from '../public/assets/space-join.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const toBuf = obj => {
  const bytes = encoder.encode(JSON.stringify(obj));
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
};
const toU8 = obj => encoder.encode(JSON.stringify(obj));
const decodeJson = bytes => JSON.parse(decoder.decode(bytes));

const makeZone = (id = 'z-1', revision = '1', x = 100, y = 100) => ({
  zone_id: id,
  title: 'Zone 1',
  revision,
  board_x: x,
  board_y: y,
  board_width: 300,
  board_height: 200,
  board_z_index: 1,
});

const makeItem = (overrides = {}) => ({
  item_id: 'note-1',
  author_device_id: 'host-1',
  title: 'LooseNote',
  kind: 'note',
  note_text: 'Body',
  item_revision: '5',
  access_generation: '7',
  board_x: 500,
  board_y: 100,
  board_width: 200,
  board_height: 100,
  board_z_index: 3,
  ...overrides,
});

const makePage = (overrides = {}) => ({
  type: 'SPACE_CATALOG_SNAPSHOT',
  catalog_version: 2,
  cursor_version: 1,
  drag_version: 1,
  space_id: 'space-room-001',
  revision: '10',
  access_generation: '7',
  space: { title: 'Room', preferred_view: 'board' },
  offset: 0,
  zones: [makeZone()],
  items: [makeItem()],
  ...overrides,
});

// 1. Catalog drag_version capability checks
{
  const runPages = pages => {
    const requests = [];
    const snapshots = [];
    const reader = createCatalogReader(
      frame => requests.push(decodeJson(frame)),
      snap => snapshots.push(snap),
      'space-room-001',
    );
    reader.refresh();
    for (const p of pages) reader.read(toBuf(p));
    return { reader, requests, snapshots };
  };

  // Strict number 1 required together with cursor_version: 1 on ALL pages.
  for (const bad of ['1', true, 0, 2, null, undefined]) {
    const { snapshots } = runPages([makePage({ drag_version: bad })]);
    assert.equal(snapshots.length, 1);
    assert.equal(snapshots[0].drag_version, undefined);
  }
  const noCursor = runPages([makePage({ cursor_version: undefined, drag_version: 1 })]);
  assert.equal(noCursor.snapshots[0].cursor_version, undefined);
  assert.equal(noCursor.snapshots[0].drag_version, undefined);

  // Two-page snapshot: missing drag_version or cursor_version on either page disables drag_version.
  const page0 = makePage({ items: [], next: 1 });
  const page1 = makePage({ zones: [], items: [makeItem()], offset: 1 });
  const bothOk = runPages([page0, page1]);
  assert.equal(bothOk.snapshots[0].cursor_version, 1);
  assert.equal(bothOk.snapshots[0].drag_version, 1);
  assert.deepEqual(bothOk.requests[0], { type: 'SPACE_SYNC_REQUEST', catalog_version: 2 });

  assert.equal(runPages([{ ...page0, drag_version: undefined }, page1]).snapshots[0].drag_version, undefined);
  assert.equal(runPages([page0, { ...page1, drag_version: undefined }]).snapshots[0].drag_version, undefined);
  assert.equal(runPages([page0, { ...page1, drag_version: '1' }]).snapshots[0].drag_version, undefined);
  assert.equal(runPages([page0, { ...page1, cursor_version: undefined }]).snapshots[0].drag_version, undefined);
  assert.equal(runPages([{ ...page0, cursor_version: true }, page1]).snapshots[0].drag_version, undefined);

  // Preserved across replacement and zone_delta.
  const replacement = makeItem({ item_revision: '6', board_x: 525, board_y: 120 });
  bothOk.reader.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED',
    base: '10',
    revision: '11',
    replacement,
  }));
  assert.equal(bothOk.snapshots.length, 2);
  assert.equal(bothOk.snapshots[1].drag_version, 1);
  assert.equal(bothOk.snapshots[1].cursor_version, 1);
  assert.equal(bothOk.snapshots[1].items[0].board_x, 525);

  bothOk.reader.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED',
    base: '11',
    revision: '12',
    zone_delta: {
      version: 1,
      kind: 'move_zone',
      access_generation: '7',
      zone_id: 'z-1',
      base_zone_revision: '1',
      zone_revision: '2',
      board_x: 150,
      board_y: 140,
      items: [],
    },
  }));
  assert.equal(bothOk.snapshots.length, 3);
  assert.equal(bothOk.snapshots[2].drag_version, 1);
  assert.equal(bothOk.snapshots[2].zones[0].board_x, 150);

  // Snapshot restart resets draftDrag so a new snapshot without drag_version does not inherit it.
  bothOk.reader.refresh();
  bothOk.reader.read(toBuf(makePage({ revision: '12', items: [], next: 1, drag_version: 1 })));
  bothOk.reader.read(toBuf(makePage({ revision: '13', offset: 0, drag_version: undefined })));
  assert.equal(bothOk.snapshots.length, 4);
  assert.equal(bothOk.snapshots[3].cursor_version, 1);
  assert.equal(bothOk.snapshots[3].drag_version, undefined);
  assert.equal(bothOk.requests.every(r => r.type === 'SPACE_SYNC_REQUEST'), true);

  // v1 catalog never gets drag_version and nothing new is sent.
  const v1 = runPages([{
    type: 'SPACE_CATALOG_SNAPSHOT',
    revision: '1',
    space: { title: 'Legacy', preferred_view: 'list' },
    offset: 0,
    items: [{ item_id: 'legacy-1' }],
    drag_version: 1,
    cursor_version: 1,
  }]);
  assert.equal(v1.snapshots[0].drag_version, undefined);
  assert.equal(v1.snapshots[0].cursor_version, undefined);
  assert.deepEqual(v1.requests, [{ type: 'SPACE_SYNC_REQUEST', catalog_version: 2 }]);
}
console.log('PASS catalog drag_version strict validation, delta/replacement preservation, restart reset');

// 2. Wire frame classifiers & decoders
{
  const validEvent = { type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'p-1', token: '42' };
  assert.equal(isDragEventFrame(toBuf(validEvent)), true);
  assert.equal(isDragPreviewFrame(toBuf(validEvent)), false);
  assert.deepEqual(decodeDragEvent(toBuf(validEvent)), validEvent);

  const deniedEvent = { type: 'SPACE_DRAG_EVENT', status: 'denied', item_id: 'note-1', peer_id: 'p-1', token: '0' };
  assert.deepEqual(decodeDragEvent(toU8(deniedEvent)), deniedEvent);
  assert.equal(decodeDragEvent(toU8({ ...deniedEvent, token: '1' })), null);
  assert.equal(decodeDragEvent(toU8({ ...validEvent, token: '0' })), null);
  assert.equal(decodeDragEvent(toU8({ ...validEvent, token: '01' })), null);
  assert.equal(decodeDragEvent(toU8({ ...validEvent, token: 42 })), null);
  assert.equal(decodeDragEvent(toU8({ ...validEvent, extra: '1' })), null);
  assert.equal(decodeDragEvent(toU8({ ...validEvent, item_id: 'bad|id' })), null);
  assert.equal(decodeDragEvent(toU8({ ...validEvent, status: 'preview' })), null);

  // Oversized drag event (>1024 B) is still classified as drag event (intercepted before catalog reader).
  const largePage = toBuf({
    type: 'SPACE_CATALOG_SNAPSHOT',
    items: [{ title: 'SPACE_DRAG_EVENT', text: 'SPACE_DRAG_PREVIEW'.repeat(100) }],
  });
  assert.equal(isDragEventFrame(largePage), false);
  assert.equal(isDragPreviewFrame(largePage), false);
  const oversizedEvent = toBuf({ ...validEvent, padding: 'x'.repeat(1200) });
  assert.equal(isDragEventFrame(oversizedEvent), true);
  assert.equal(decodeDragEvent(oversizedEvent), null);

  const validPreview = { type: 'SPACE_DRAG_PREVIEW', token: '42', seq: '1', x: '-10000000', y: '1e7' };
  assert.equal(isDragPreviewFrame(toU8(validPreview)), true);
  assert.equal(isDragEventFrame(toU8(validPreview)), false);
  assert.deepEqual(decodeDragPreview(toU8(validPreview)), {
    type: 'SPACE_DRAG_PREVIEW', token: '42', seq: 1, x: -1e7, y: 1e7,
  });
  for (const bad of [
    { token: '0' },
    { seq: '0' },
    { seq: '9007199254740992' },
    { x: '10000001' },
    { y: 'NaN' },
    { x: 'Infinity' },
    { x: ' 1 ' },
    { x: 1 },
    { extra: 'x' },
  ]) {
    assert.equal(decodeDragPreview(toU8({ ...validPreview, ...bad })), null);
  }
  const oversizedPreview = toU8({ ...validPreview, pad: 'p'.repeat(1200) });
  assert.equal(isDragPreviewFrame(oversizedPreview), true);
  assert.equal(decodeDragPreview(oversizedPreview), null);
  assert.equal(decodeDragPreview(new Uint8Array([0xff, 0xfe])), null);
}
console.log('PASS drag wire classifiers and decoders');

// 3. Drag guest state machine with controlled monotonic clock
{
  let now = 1000;
  let open = true;
  let previewOpen = true;
  let unorderedAttached = true;
  let role = 'member';
  const control = [];
  const previews = [];
  const events = [];
  const clock = { now: () => now };

  const guest = createDragGuest({
    selfId: 'self-1',
    role: () => role,
    spaceId: 'space-room-001',
    current: () => open,
    sendControl: frame => { control.push(decodeJson(frame)); return true; },
    sendPreview: frame => { previews.push(decodeJson(frame)); return true; },
    isPreviewOpen: () => previewOpen,
    isUnorderedAttached: () => unorderedAttached,
    onDrag: ev => events.push(ev),
  }, clock);

  const loose = makeItem();
  const child = makeItem({ item_id: 'child-1', zone_id: 'z-1' });
  const catalog = {
    catalog_version: 2,
    cursor_version: 1,
    drag_version: 1,
    space_id: 'space-room-001',
    revision: '10',
    access_generation: '7',
    space: { title: 'Room', preferred_view: 'board' },
    zones: [makeZone()],
    items: [loose, child],
  };

  // Old/incompatible catalogs send nothing.
  for (const bad of [
    { ...catalog, catalog_version: 1 },
    { ...catalog, cursor_version: undefined },
    { ...catalog, drag_version: undefined },
    { ...catalog, drag_version: '1' },
    { ...catalog, space_id: 'other-room' },
  ]) {
    assert.equal(guest.sync(bad), false);
    assert.equal(control.length, 0);
  }
  unorderedAttached = false;
  assert.equal(guest.sync(catalog), false);
  assert.equal(control.length, 0);
  unorderedAttached = true;

  // Subscribes exactly once per generation.
  assert.equal(guest.sync(catalog), true);
  assert.equal(guest.sync(catalog), true);
  assert.equal(guest.sync({ ...catalog, revision: '11' }), true);
  assert.deepEqual(control, [{ type: 'SPACE_DRAG_SUBSCRIBE' }]);
  assert.equal(guest.subscribed(), true);

  // Begin rejects zone objects, nested cards, stale revisions, wrong generation.
  assert.equal(guest.begin(makeZone()), false);
  assert.equal(guest.begin(child), false);
  assert.equal(guest.begin({ ...loose, item_revision: '4' }), false);
  assert.equal(guest.begin({ ...loose, access_generation: '6' }), false);
  assert.equal(guest.begin(loose), true);
  assert.deepEqual(control.at(-1), { type: 'SPACE_DRAG_BEGIN', item_id: 'note-1', revision: '5' });

  // Denied event does not create an active drag; foreign denied ignored.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'denied', item_id: 'note-1', peer_id: 'other-1', token: '0',
  })), false);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'denied', item_id: 'note-1', peer_id: 'self-1', token: '0',
  })), true);
  assert.equal(guest.activeDrags().length, 0);

  // Self granted, 50ms preview throttle, monotonic seq, ±1e7 bounds, catalog unmutated.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'self-1', token: '10',
  })), true);
  assert.equal(guest.preview('10', 10000001, 0), false);
  assert.equal(guest.preview('10', NaN, 0), false);
  assert.equal(guest.preview('10', -1e7, 1e7), true);
  assert.deepEqual(previews[0], { type: 'SPACE_DRAG_PREVIEW', token: '10', seq: '1', x: '-10000000', y: '10000000' });
  now += 49;
  assert.equal(guest.preview('10', 2, 3), false);
  now += 1;
  assert.equal(guest.preview('10', 510.5, 112.25), true);
  assert.deepEqual(previews[1], { type: 'SPACE_DRAG_PREVIEW', token: '10', seq: '2', x: '510.5', y: '112.25' });
  // Confirmed catalog item was NOT mutated.
  assert.equal(loose.board_x, 500);
  assert.equal(loose.board_y, 100);
  assert.deepEqual(guest.displayPosition('note-1'), {
    x: 510.5, y: 112.25, dragging: true, token: '10', peer_id: 'self-1',
  });

  // Preview channel closed drops without bumping seq.
  previewOpen = false;
  now += 100;
  assert.equal(guest.preview('10', 600, 120), false);
  previewOpen = true;
  assert.equal(guest.preview('10', 600, 120), true);
  assert.equal(previews[2].seq, '3');

  // Cannot cancel foreign token; can cancel own token.
  assert.equal(guest.cancel('999'), false);
  assert.equal(guest.cancel('10'), true);
  assert.deepEqual(control.at(-1), { type: 'SPACE_DRAG_CANCEL', token: '10' });

  // Released rolls back displayPosition and prevents late preview/grant resurrection.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'released', item_id: 'note-1', peer_id: 'self-1', token: '10',
  })), true);
  assert.deepEqual(guest.displayPosition('note-1'), {
    x: 500, y: 100, dragging: false, token: null, peer_id: null,
  });
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '10', seq: '4', x: '999', y: '999',
  })), false);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'other-1', token: '10',
  })), false);

  // Late finish with released token is still allowed for host arbitration.
  assert.equal(guest.canFinish(loose, 700, 200, '10'), true);
  assert.equal(guest.canFinish(loose, 10000001, 200, '10'), false);
  assert.equal(guest.canFinish(child, 700, 200, '10'), false);

  // Remote drag: gaps allowed, reorder/dup dropped, duplicate item_id grant rejected.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'other-1', token: '11',
  })), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'other-2', token: '12',
  })), false);
  assert.equal(guest.cancel('11'), false);
  assert.equal(guest.preview('11', 1, 2), false);
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '11', seq: '5', x: '610.5', y: '-12.25',
  })), true);
  assert.deepEqual(events.at(-1), {
    status: 'preview', item_id: 'note-1', peer_id: 'other-1', token: '11', point: { x: 610.5, y: -12.25 },
  });
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '11', seq: '5', x: '1', y: '2',
  })), false);
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '11', seq: '3', x: '1', y: '2',
  })), false);
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '11', seq: '9', x: '620', y: '-20',
  })), true);
  assert.deepEqual(guest.displayPosition('note-1'), {
    x: 620, y: -20, dragging: true, token: '11', peer_id: 'other-1',
  });

  // Generation change clears active drags, emits released, rolls back, re-subscribes once.
  const subCountBefore = control.filter(m => m.type === 'SPACE_DRAG_SUBSCRIBE').length;
  const nextGenCatalog = {
    ...catalog,
    revision: '12',
    access_generation: '8',
    items: [makeItem({ access_generation: '8' })],
  };
  assert.equal(guest.sync(nextGenCatalog), true);
  assert.equal(control.filter(m => m.type === 'SPACE_DRAG_SUBSCRIBE').length, subCountBefore + 1);
  assert.equal(guest.activeDrags().length, 0);
  assert.deepEqual(events.at(-1), {
    status: 'released', item_id: 'note-1', peer_id: 'other-1', token: '11', point: null,
  });
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '11', seq: '10', x: '700', y: '700',
  })), false);

  // An older grant that was never observed cannot enter a newer generation.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'other-1', token: '9',
  })), false);

  // 32 active drag cap.
  for (let i = 1; i <= 32; i++) {
    assert.equal(guest.receiveEvent(toBuf({
      type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: `item-${i}`, peer_id: `peer-${i}`, token: String(100 + i),
    })), true);
  }
  assert.equal(guest.activeDrags().length, 32);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'item-33', peer_id: 'peer-33', token: '133',
  })), false);
  // Release one, then 33rd is allowed.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'released', item_id: 'item-1', peer_id: 'peer-1', token: '101',
  })), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'item-33', peer_id: 'peer-33', token: '133',
  })), true);

  // Role loss from member to viewer releases own drag and blocks begin/preview/cancel/finish.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'released', item_id: 'item-2', peer_id: 'peer-2', token: '102',
  })), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'item-1', peer_id: 'self-1', token: '200',
  })), true);
  role = 'viewer';
  assert.equal(guest.begin(nextGenCatalog.items[0]), false);
  assert.equal(guest.preview('200', 1, 2), false);
  assert.equal(guest.cancel('200'), false);
  assert.equal(guest.canFinish(nextGenCatalog.items[0], 1, 2, '200'), false);
  assert.deepEqual(events.at(-1), {
    status: 'released', item_id: 'item-1', peer_id: 'self-1', token: '200', point: null,
  });

  // Viewer still receives remote events.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'item-1', peer_id: 'other-2', token: '201',
  })), true);
  assert.equal(guest.receivePreview(toU8({
    type: 'SPACE_DRAG_PREVIEW', token: '201', seq: '1', x: '42', y: '-13',
  })), true);

  // Close clears all active drags and blocks further events.
  guest.close();
  assert.equal(guest.activeDrags().length, 0);
  assert.equal(guest.subscribed(), false);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'item-z', peer_id: 'other-2', token: '300',
  })), false);
  open = false;
  assert.equal(guest.sync(nextGenCatalog), false);
}
console.log('PASS drag guest state machine, throttling, rollback, generation change, role downgrade, 32-drag limit');

// 4. Single unordered channel multiplexing & bufferedAmount drop via connectCursorGuest
{
  const channels = [];
  const cursorEvents = [];
  const dragEvents = [];
  let detached = 0;
  let open = true;
  const pc = {
    sctp: { maxMessageSize: 16384 },
    createDataChannel(label, options) {
      assert.equal(label, 'downdone-space-cursor-v1');
      assert.deepEqual(options, { ordered: false, maxRetransmits: 0 });
      const sent = [];
      const dc = {
        readyState: 'open',
        bufferedAmount: 0,
        sent,
        send(bytes) { sent.push(bytes); },
        close() { this.readyState = 'closed'; },
      };
      channels.push(dc);
      return dc;
    },
  };
  let drag;
  const cursors = connectCursorGuest({
    pc,
    selfId: 'self-1',
    role: 'member',
    spaceId: 'space-room-001',
    current: () => open,
    onCursor: ev => cursorEvents.push(ev),
    onMessage: data => (drag ? (drag.receivePreview(data) || isDragPreviewFrame(data)) : false),
    onDetach: () => { detached += 1; drag?.reset(); },
  });
  drag = createDragGuest({
    selfId: 'self-1',
    role: 'member',
    spaceId: 'space-room-001',
    current: () => open,
    sendControl: () => true,
    sendPreview: bytes => cursors.sendUnordered(bytes),
    isPreviewOpen: () => cursors.isOpen(),
    isUnorderedAttached: () => cursors.isAttached(),
    onDrag: ev => dragEvents.push(ev),
  }, { now: () => 500 });

  const catalog = makePage();
  cursors.sync(catalog);
  assert.equal(drag.sync(catalog), true);
  assert.equal(channels.length, 1);
  assert.equal(cursors.isAttached(), true);
  assert.equal(cursors.isOpen(), true);

  // bufferedAmount > 4096 drops preview without error.
  drag.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-1', peer_id: 'self-1', token: '7',
  }));
  channels[0].bufferedAmount = 4096;
  assert.equal(drag.preview('7', 10, 20), false);
  assert.equal(channels[0].sent.length, 0);
  channels[0].bufferedAmount = 0;
  assert.equal(drag.preview('7', 10, 20), true);
  assert.equal(channels[0].sent.length, 1);
  assert.deepEqual(decodeJson(channels[0].sent[0]), {
    type: 'SPACE_DRAG_PREVIEW', token: '7', seq: '1', x: '10', y: '20',
  });

  // Incoming cursor goes to cursor handler; incoming drag preview (valid or malformed) never enters cursor handler.
  drag.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'note-2', peer_id: 'peer-2', token: '8',
  }));
  channels[0].onmessage({ data: toBuf({ type: 'SPACE_DRAG_PREVIEW', token: '8', seq: '1', x: '3', y: '4' }) });
  channels[0].onmessage({ data: toBuf({ type: 'SPACE_DRAG_PREVIEW', token: '8', seq: 'bad', x: '3', y: '4' }) });
  assert.equal(cursorEvents.length, 0);
  assert.equal(dragEvents.at(-1).status, 'preview');
  const cursorFrame = { type: 'SPACE_CURSOR', v: 1, seq: 1, peer_id: 'peer-2', name: 'Bob', color: 1, epoch: 1, x: 5, y: 6 };
  channels[0].onmessage({ data: toBuf(cursorFrame) });
  assert.equal(cursorEvents.length, 1);
  assert.deepEqual(cursorEvents[0], cursorFrame);
  assert.equal(decodeCursor(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '8', seq: '2', x: '1', y: '2' }), true), null);

  // Closing unordered channel detaches and resets active drags.
  channels[0].onclose();
  assert.equal(detached, 1);
  assert.equal(cursors.isAttached(), false);
  assert.equal(drag.subscribed(), false);
  assert.equal(drag.activeDrags().length, 0);
  assert.equal(dragEvents.at(-1).status, 'released');
  open = false;
  cursors.close();
  drag.close();
}
console.log('PASS single unordered channel multiplexing, bufferedAmount limit and detach cleanup');

// 5. Signed SPACE_MOVE with drag_token preserves exact canonical signature bytes
{
  const item = makeItem({ item_revision: '9007199254740993' });
  const join = await buildSpaceJoin({
    spaceId: 'space-room-001',
    inviteId: 'inv-1',
    secretB64: Buffer.alloc(32, 1).toString('base64url'),
    nonce: 'nonce-1',
    displayName: 'Member',
    pin: '1234',
  });
  const verifySig = async (op) => {
    const key = await webcrypto.subtle.importKey(
      'raw',
      Buffer.from(join.publicKeyB64, 'base64url'),
      { name: 'ECDSA', namedCurve: 'P-256' },
      false,
      ['verify'],
    );
    const bytes = await canonicalOperationBytes({
      ...op,
      base_item_revision: '9007199254740993',
      access_generation: '7',
    });
    return webcrypto.subtle.verify(
      { name: 'ECDSA', hash: 'SHA-256' },
      key,
      Buffer.from(op.signature_b64, 'base64url'),
      bytes,
    );
  };

  // Normal move without drag_token unchanged.
  const plain = await buildSpaceMove(join, 'member', item, 12.5, -4.25);
  const plainEnv = decodeJson(plain.frame);
  assert.equal(plainEnv.type, 'SPACE_MOVE');
  assert.equal('drag_token' in plainEnv, false);
  assert.equal(await verifySig(JSON.parse(plainEnv.operation)), true);

  // Drag finish with drag_token keeps drag_token in outer envelope only and preserves signed bytes.
  const dragged = await buildSpaceMove(join, 'member', item, 751.5, -88.25, '42');
  const dragEnv = decodeJson(dragged.frame);
  assert.equal(dragEnv.type, 'SPACE_MOVE');
  assert.equal(dragEnv.drag_token, '42');
  assert.equal(dragged.frame.byteLength <= 4096, true);
  assert.match(dragEnv.operation, /"base_item_revision":9007199254740993,/);
  assert.equal('drag_token' in JSON.parse(dragEnv.operation), false);
  const op = JSON.parse(dragEnv.operation);
  const digest = createHash('sha256').update(op.payload_json).digest('hex');
  const manualBytes = Buffer.from(
    'DownDone-Space-Op-v1\0' +
    [op.op_id, op.space_id, op.author_device_id, '9007199254740993', 'move_item', op.target_item_id, '7', op.created_at_ms, digest].join('|'),
  );
  const pub = await webcrypto.subtle.importKey(
    'raw', Buffer.from(join.publicKeyB64, 'base64url'), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'],
  );
  assert.equal(await webcrypto.subtle.verify(
    { name: 'ECDSA', hash: 'SHA-256' }, pub, Buffer.from(op.signature_b64, 'base64url'), manualBytes,
  ), true);

  // Invalid drag finish inputs rejected.
  for (const [roleArg, it, x, y, tok] of [
    ['viewer', item, 1, 2, '42'],
    ['member', { ...item, zone_id: 'z-1' }, 1, 2, '42'],
    ['member', item, 1, 2, '0'],
    ['member', item, 1, 2, '01'],
    ['member', item, 1, 2, 42],
    ['member', item, 10000001, 2, '42'],
    ['member', item, 1, -10000001, '42'],
  ]) {
    await assert.rejects(buildSpaceMove(join, roleArg, it, x, y, tok));
  }
}
console.log('PASS signed SPACE_MOVE with drag_token preserves canonical signed bytes');
