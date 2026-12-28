import assert from 'node:assert/strict';
import { webcrypto } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createCatalogReader } from '../public/assets/space-catalog.js';
import {
  childDisplayPosition,
  createDragGuest,
  decodeDragBegin,
  decodeDragCancel,
  decodeDragEvent,
  decodeDragPreview,
  decodeDragSubscribe,
  isDragEventFrame,
  isDragPreviewFrame,
} from '../public/assets/space-drag.js';
import {
  buildSpaceJoin,
  buildSpaceMove,
  buildSpaceZoneCommand,
  canonicalOperationBytes,
  createSpaceZoneSender,
} from '../public/assets/space-join.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const toBuf = obj => {
  const bytes = encoder.encode(JSON.stringify(obj));
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
};
const toU8 = obj => encoder.encode(JSON.stringify(obj));
const decodeJson = bytes => JSON.parse(decoder.decode(bytes));

const fixtureUrl = new URL('../../../fixtures/stage7/space-zone-drag-vectors.json', import.meta.url);
const fixture = JSON.parse(readFileSync(fixtureUrl, 'utf8'));

const sid = 'space-zone-drag-js';
const makeZone = (id = 'z-1', revision = '3', x = 100, y = 100) => ({
  zone_id: id,
  title: 'Zone ' + id,
  revision,
  board_x: x,
  board_y: y,
  board_width: 400,
  board_height: 300,
  board_z_index: 1,
});
const makeItem = (overrides = {}) => ({
  item_id: 'card-1',
  author_device_id: 'host-1',
  title: 'Card',
  kind: 'note',
  note_text: 'Body',
  item_revision: '9007199254740993',
  access_generation: '7',
  board_x: 120.5,
  board_y: 130.25,
  board_width: 180,
  board_height: 90,
  board_z_index: 2,
  ...overrides,
});
const makePage = (overrides = {}) => ({
  type: 'SPACE_CATALOG_SNAPSHOT',
  catalog_version: 2,
  zone_commands_version: 1,
  cursor_version: 1,
  drag_version: 1,
  zone_drag_version: 1,
  space_id: sid,
  revision: '10',
  access_generation: '7',
  space: { title: 'ZoneDrag', preferred_view: 'board' },
  offset: 0,
  zones: [makeZone()],
  items: [makeItem({ zone_id: 'z-1' })],
  ...overrides,
});

const runPages = pages => {
  const requests = [];
  const snapshots = [];
  const reader = createCatalogReader(
    frame => requests.push(decodeJson(frame)),
    snap => snapshots.push(snap),
    sid,
  );
  reader.refresh();
  for (const p of pages) reader.read(toBuf(p));
  return { reader, requests, snapshots };
};

// 1. All 7 sections of fixtures/stage7/space-zone-drag-vectors.json
{
  // 1a. All 13 snapshot_capabilities
  assert.equal(fixture.snapshot_capabilities.length, 13);
  for (const vec of fixture.snapshot_capabilities) {
    const flags = vec.page;
    const isV2 = flags.catalog_version === 2;
    const page = isV2
      ? {
          type: 'SPACE_CATALOG_SNAPSHOT',
          catalog_version: 2,
          space_id: sid,
          revision: '10',
          access_generation: '7',
          space: { title: 'Caps', preferred_view: 'board' },
          offset: 0,
          zones: [],
          items: [makeItem()],
          ...Object.fromEntries(
            ['zone_commands_version', 'cursor_version', 'drag_version', 'zone_drag_version']
              .filter(k => k in flags)
              .map(k => [k, flags[k]]),
          ),
        }
      : {
          type: 'SPACE_CATALOG_SNAPSHOT',
          revision: '10',
          space: { title: 'Caps', preferred_view: 'board' },
          offset: 0,
          items: [{ item_id: 'card-1', title: 'Old' }],
        };
    const { snapshots } = runPages([page]);
    assert.equal(snapshots.length, 1, vec.label);
    const snap = snapshots[0];
    assert.equal(snap.zone_commands_version === 1, vec.supportsZoneCommands, `${vec.label}: zone_commands_version`);
    assert.equal(snap.cursor_version === 1, vec.supportsCursors, `${vec.label}: cursor_version`);
    assert.equal(snap.drag_version === 1, vec.supportsDrag, `${vec.label}: drag_version`);
    assert.equal(snap.zone_drag_version === 1, vec.supportsZoneDrag, `${vec.label}: zone_drag_version`);
  }

  // 1b. subscribe_frames
  for (const vec of fixture.subscribe_frames) {
    const parsed = decodeDragSubscribe(toU8(vec.frame));
    assert.equal(parsed !== null, vec.valid, `subscribe: ${vec.label}`);
    if (parsed) {
      assert.equal(parsed.zone_drag_version, vec.zoneDragVersion, `subscribe version: ${vec.label}`);
    }
  }

  // 1c. begin_frames
  for (const vec of fixture.begin_frames) {
    const bytes = toU8(vec.frame);
    const leg = decodeDragBegin(bytes, false);
    const ext = decodeDragBegin(bytes, true);
    assert.equal(leg !== null, vec.legacyValid, `begin legacy: ${vec.label}`);
    assert.equal(ext !== null, vec.extendedValid, `begin extended: ${vec.label}`);
    if (ext) {
      const kind = 'item_id' in ext ? 'card' : ext.target_kind;
      const id = 'item_id' in ext ? ext.item_id : ext.target_id;
      const zoneId = ext.zone_id ?? null;
      const zoneRev = ext.zone_revision ?? null;
      assert.equal(kind, vec.targetKind, `begin kind: ${vec.label}`);
      assert.equal(id, vec.targetId, `begin id: ${vec.label}`);
      assert.equal(zoneId, vec.zoneId, `begin zoneId: ${vec.label}`);
      assert.equal(ext.revision, vec.revision, `begin rev: ${vec.label}`);
      assert.equal(zoneRev, vec.zoneRevision, `begin zoneRev: ${vec.label}`);
    }
  }

  // 1d. event_frames
  for (const vec of fixture.event_frames) {
    const bytes = toU8(vec.frame);
    const leg = decodeDragEvent(bytes, false);
    const ext = decodeDragEvent(bytes, true);
    assert.equal(leg !== null, vec.legacyValid, `event legacy: ${vec.label}`);
    assert.equal(ext !== null, vec.extendedValid, `event extended: ${vec.label}`);
    if (ext) {
      const kind = 'item_id' in ext ? 'card' : ext.target_kind;
      const id = 'item_id' in ext ? ext.item_id : ext.target_id;
      const zoneId = ext.zone_id ?? null;
      assert.equal(ext.status, vec.status, `event status: ${vec.label}`);
      assert.equal(kind, vec.targetKind, `event kind: ${vec.label}`);
      assert.equal(id, vec.targetId, `event id: ${vec.label}`);
      assert.equal(zoneId, vec.zoneId, `event zoneId: ${vec.label}`);
      assert.equal(ext.peer_id, vec.peerId, `event peerId: ${vec.label}`);
      assert.equal(ext.token, vec.token, `event token: ${vec.label}`);
    }
  }

  // 1e. preview_frames
  for (const vec of fixture.preview_frames) {
    const parsed = decodeDragPreview(toU8(vec.frame));
    assert.equal(parsed !== null, vec.valid, `preview: ${vec.label}`);
    if (parsed) {
      assert.equal(parsed.token, vec.token, `preview token: ${vec.label}`);
      assert.equal(String(parsed.seq), vec.seq, `preview seq: ${vec.label}`);
      assert.equal(parsed.x, vec.x, `preview x: ${vec.label}`);
      assert.equal(parsed.y, vec.y, `preview y: ${vec.label}`);
    }
  }

  // 1f. cancel_frames
  for (const vec of fixture.cancel_frames) {
    const parsed = decodeDragCancel(toU8(vec.frame));
    assert.equal(parsed !== null, vec.valid, `cancel: ${vec.label}`);
    if (parsed) {
      assert.equal(parsed.token, vec.token, `cancel token: ${vec.label}`);
    }
  }

  // 1g. zone_command_envelopes
  for (const vec of fixture.zone_command_envelopes) {
    const raw = vec.envelope.drag_token;
    const valid = typeof raw === 'string' && /^[1-9]\d{0,15}$/.test(raw) && Number.isSafeInteger(Number(raw));
    assert.equal(valid, vec.dragTokenValid, `envelope token: ${vec.label}`);
    if (valid) {
      const op = JSON.parse(vec.envelope.operation);
      assert.equal('drag_token' in op, false, `envelope keeps drag_token outside op: ${vec.label}`);
    }
  }
}

// 2. Mixed pages, draft restart reset, replacement & zone_delta preservation
{
  const p0 = makePage({ items: [], next: 1 });
  const p1 = makePage({ zones: [], items: [makeItem({ zone_id: 'z-1' })], offset: 1 });
  const ok = runPages([p0, p1]);
  assert.equal(ok.snapshots[0].zone_drag_version, 1);

  assert.equal(runPages([{ ...p0, zone_drag_version: undefined }, p1]).snapshots[0].zone_drag_version, undefined);
  assert.equal(runPages([p0, { ...p1, zone_drag_version: undefined }]).snapshots[0].zone_drag_version, undefined);
  assert.equal(runPages([p0, { ...p1, zone_drag_version: true }]).snapshots[0].zone_drag_version, undefined);
  assert.equal(runPages([p0, { ...p1, zone_drag_version: '1' }]).snapshots[0].zone_drag_version, undefined);

  // Restart with offset 0 without zone_drag_version resets it cleanly.
  const restarted = runPages([p0, makePage({ revision: '11', zone_drag_version: undefined })]);
  assert.equal(restarted.snapshots[0].drag_version, 1);
  assert.equal(restarted.snapshots[0].zone_drag_version, undefined);

  // Replacement & zone_delta preserve zone_drag_version: 1.
  const looseCard = makeItem({ item_id: 'loose-1', zone_id: null, item_revision: '5', board_x: 500, board_y: 100 });
  const both = runPages([makePage({ items: [makeItem({ zone_id: 'z-1' }), looseCard] })]);
  assert.equal(both.snapshots[0].zone_drag_version, 1);
  both.reader.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
    replacement: { ...looseCard, item_revision: '6', board_x: 510, board_y: 105 },
  }));
  assert.equal(both.snapshots[1].zone_drag_version, 1);
  both.reader.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED', base: '11', revision: '12',
    zone_delta: {
      version: 1, kind: 'move_zone', access_generation: '7',
      zone_id: 'z-1', base_zone_revision: '3', zone_revision: '4',
      board_x: 150, board_y: 140,
      items: [{ item_id: 'card-1', board_x: 170.5, board_y: 170.25 }],
    },
  }));
  assert.equal(both.snapshots[2].zone_drag_version, 1);
  assert.equal(both.snapshots[2].zones[0].board_x, 150);
  assert.equal(both.snapshots[2].items[0].board_x, 170.5);
}

// 3. Large catalog snapshot/changed containing literal protocol text stays isolated
{
  const textWithTags = 'Notes: SPACE_DRAG_EVENT SPACE_DRAG_PREVIEW zone_drag_version ' + 'Ж'.repeat(1600);
  const bigPage = makePage({
    items: [makeItem({ zone_id: 'z-1', note_text: textWithTags })],
  });
  const bigBytes = toBuf(bigPage);
  assert.ok(bigBytes.byteLength > 1024);
  assert.equal(isDragEventFrame(bigBytes), false);
  assert.equal(isDragPreviewFrame(bigBytes), false);
  const { snapshots } = runPages([bigPage]);
  assert.equal(snapshots[0].zone_drag_version, 1);
  assert.equal(snapshots[0].items[0].note_text, textWithTags);

  const bigChange = toBuf({
    type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
    replacement: makeItem({ item_id: 'loose-x', zone_id: null, note_text: textWithTags }),
  });
  assert.ok(bigChange.byteLength > 1024);
  assert.equal(isDragEventFrame(bigChange), false);
  assert.equal(isDragPreviewFrame(bigChange), false);

  const oversizedEvent = toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'z-1',
    peer_id: 'p-1', token: '1', pad: 'x'.repeat(1200),
  });
  assert.equal(isDragEventFrame(oversizedEvent), true);
  assert.equal(decodeDragEvent(oversizedEvent, true), null);
}

// 4. Legacy default (zoneDrag: false) for Windows compatibility + old host safety
{
  const control = [];
  const events = [];
  const guest = createDragGuest({
    selfId: 'self-1', role: 'member', spaceId: sid,
    current: () => true,
    sendControl: b => { control.push(decodeJson(b)); return true; },
    sendPreview: () => true,
    onDrag: e => events.push(e),
  });
  const catalog = runPages([makePage()]).snapshots[0];
  assert.equal(guest.sync(catalog), true);
  assert.deepEqual(control, [{ type: 'SPACE_DRAG_SUBSCRIBE' }]);
  assert.equal(guest.zoneDragSubscribed(), false);
  assert.equal(guest.beginZone(catalog.zones[0]), false);
  assert.equal(guest.begin(catalog.items[0]), false);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'z-1',
    peer_id: 'other-1', token: '1',
  })), false);
  assert.equal(events.length, 0);
}

// 5. Full extended drag guest state machine: same-ID isolation, UInt64, zero drift,
//    siblings, conflicts, late/stale/reordered previews, role loss, cap 32, generation & downgrade.
{
  let now = 1000;
  let role = 'member';
  let open = true;
  const control = [];
  const previews = [];
  const events = [];
  const guest = createDragGuest({
    selfId: 'self-1',
    role: () => role,
    spaceId: sid,
    current: () => open,
    zoneDrag: true,
    sendControl: b => { control.push(decodeJson(b)); return true; },
    sendPreview: b => { previews.push(decodeJson(b)); return true; },
    onDrag: e => events.push(e),
  }, { now: () => now });

  const oldCatalog = runPages([makePage({ zone_drag_version: undefined })]).snapshots[0];
  assert.equal(guest.sync(oldCatalog), true);
  assert.deepEqual(control.at(-1), { type: 'SPACE_DRAG_SUBSCRIBE' });
  assert.equal(guest.zoneDragSubscribed(), false);
  assert.equal(guest.beginZone(oldCatalog.zones[0]), false);

  // Upgrading to a full zone_drag_version: 1 catalog re-subscribes cleanly with zone_drag_version: 1.
  const fullCatalog = runPages([makePage({
    zones: [
      makeZone('z-1', '18446744073709551614', 100.25, -40.5),
      makeZone('same-id', '3', 800, 100),
    ],
    items: [
      makeItem({ item_id: 'c-1', zone_id: 'z-1', item_revision: '9007199254740993', board_x: 120.75, board_y: -10.25 }),
      makeItem({ item_id: 'c-2', zone_id: 'z-1', item_revision: '5', board_x: 260.5, board_y: 12.75 }),
      makeItem({ item_id: 'same-id', zone_id: null, item_revision: '2', board_x: 800, board_y: 400 }),
    ],
  })]).snapshots[0];
  assert.equal(guest.sync(fullCatalog), true);
  assert.deepEqual(control.at(-1), { type: 'SPACE_DRAG_SUBSCRIBE', zone_drag_version: 1 });
  assert.equal(guest.zoneDragSubscribed(), true);

  // Begin zone with full UInt64 revision preserved as exact decimal string.
  assert.equal(guest.beginZone(fullCatalog.zones[0]), true);
  assert.deepEqual(control.at(-1), {
    type: 'SPACE_DRAG_BEGIN', target_kind: 'zone', target_id: 'z-1', revision: '18446744073709551614',
  });
  // Begin nested card includes real parent zone_id and zone_revision.
  assert.equal(guest.begin(fullCatalog.items[0]), true);
  assert.deepEqual(control.at(-1), {
    type: 'SPACE_DRAG_BEGIN', target_kind: 'card', target_id: 'c-1',
    revision: '9007199254740993', zone_id: 'z-1', zone_revision: '18446744073709551614',
  });

  // Same-ID free card and zone do NOT conflict.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', item_id: 'same-id', peer_id: 'other-1', token: '10',
  })), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'same-id', peer_id: 'other-2', token: '11',
  })), true);
  // Nested card inside zone 'same-id' DOES conflict with zone 'same-id'.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'card', target_id: 'nested-x', zone_id: 'same-id',
    peer_id: 'other-3', token: '12',
  })), false);
  // Display position lookups stay strictly separated by namespace.
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '10', seq: '1', x: '900', y: '410' })), true);
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '11', seq: '1', x: '810', y: '120' })), true);
  assert.equal(guest.displayPosition('same-id').x, 900);
  assert.equal(guest.displayZonePosition('same-id').x, 810);
  assert.equal(guest.displayPosition({ item_id: 'same-id', space_id: 'other-space' }), null);
  assert.equal(guest.displayZonePosition({ zone_id: 'same-id', space_id: 'other-space' }), null);

  // Release both same-id drags.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'released', item_id: 'same-id', peer_id: 'other-1', token: '10',
  })), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'released', target_kind: 'zone', target_id: 'same-id', peer_id: 'other-2', token: '11',
  })), true);
  assert.equal(guest.displayPosition('same-id').x, 800);
  assert.equal(guest.displayZonePosition('same-id').x, 800);

  // Zone preview derives child coordinates with zero accumulated drift over 1000 steps.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'z-1', peer_id: 'other-1', token: '20',
  })), true);
  // Child of z-1 blocked while zone is granted.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'card', target_id: 'c-1', zone_id: 'z-1',
    peer_id: 'other-2', token: '21',
  })), false);
  const confirmedZ = fullCatalog.zones[0];
  const confirmedC = fullCatalog.items[0];
  for (let i = 1; i <= 1000; i++) {
    const px = confirmedZ.board_x + i * 0.1;
    const py = confirmedZ.board_y - i * 0.2;
    assert.equal(guest.receivePreview(toU8({
      type: 'SPACE_DRAG_PREVIEW', token: '20', seq: String(i), x: String(px), y: String(py),
    })), true);
    const derived = guest.displayPosition('c-1');
    const expected = childDisplayPosition(
      { x: confirmedC.board_x, y: confirmedC.board_y },
      { x: confirmedZ.board_x, y: confirmedZ.board_y },
      { x: px, y: py },
    );
    assert.equal(derived.x, expected.x);
    assert.equal(derived.y, expected.y);
    assert.equal(confirmedC.board_x, 120.75); // Catalog never mutated!
  }
  // Out-of-order / duplicate seq rejected.
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '20', seq: '999', x: '0', y: '0' })), false);
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '20', seq: '1000', x: '0', y: '0' })), false);
  // Release restores confirmed positions.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'released', target_kind: 'zone', target_id: 'z-1', peer_id: 'other-1', token: '20',
  })), true);
  assert.equal(guest.displayPosition('c-1').x, confirmedC.board_x);
  assert.equal(guest.displayZonePosition('z-1').y, confirmedZ.board_y);
  // Late preview after release cannot resurrect.
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '20', seq: '1001', x: '50', y: '50' })), false);
  // Reusing older grant token rejected.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'z-1', peer_id: 'other-1', token: '19',
  })), false);

  // Two siblings of z-1 drag and preview independently.
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'card', target_id: 'c-1', zone_id: 'z-1',
    peer_id: 'other-1', token: '30',
  })), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'card', target_id: 'c-2', zone_id: 'z-1',
    peer_id: 'other-2', token: '31',
  })), true);
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '30', seq: '1', x: '150', y: '20' })), true);
  assert.equal(guest.receivePreview(toU8({ type: 'SPACE_DRAG_PREVIEW', token: '31', seq: '1', x: '300', y: '40' })), true);
  assert.equal(guest.displayPosition('c-1').x, 150);
  assert.equal(guest.displayPosition('c-2').x, 300);

  // Capability downgrade (loss of zone_drag_version) releases active extended drags and re-subscribes legacy.
  const subBeforeDowngrade = control.filter(m => m.type === 'SPACE_DRAG_SUBSCRIBE').length;
  assert.equal(guest.sync({ ...fullCatalog, zone_drag_version: undefined }), true);
  assert.equal(guest.zoneDragSubscribed(), false);
  assert.equal(guest.activeDrags().length, 0);
  assert.equal(guest.displayPosition('c-1').x, confirmedC.board_x);
  assert.equal(control.filter(m => m.type === 'SPACE_DRAG_SUBSCRIBE').length, subBeforeDowngrade + 1);
  assert.deepEqual(control.at(-1), { type: 'SPACE_DRAG_SUBSCRIBE' });

  // Upgrade back, verify role loss releases own zone drag, and 32-lease cap.
  assert.equal(guest.sync(fullCatalog), true);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'z-1', peer_id: 'self-1', token: '40',
  })), true);
  role = 'viewer';
  assert.equal(guest.beginZone(fullCatalog.zones[0]), false);
  assert.equal(guest.canFinishZone(fullCatalog.zones[0], 1, 2, '40'), false);
  assert.equal(guest.activeDrags().length, 0);

  role = 'member';
  for (let i = 1; i <= 32; i++) {
    assert.equal(guest.receiveEvent(toBuf({
      type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: `cap-${i}`,
      peer_id: `peer-${i}`, token: String(100 + i),
    })), true);
  }
  assert.equal(guest.activeDrags().length, 32);
  assert.equal(guest.receiveEvent(toBuf({
    type: 'SPACE_DRAG_EVENT', status: 'granted', target_kind: 'zone', target_id: 'cap-33',
    peer_id: 'peer-33', token: '133',
  })), false);

  // Generation change clears everything and rolls back.
  assert.equal(guest.sync({ ...fullCatalog, access_generation: '8', revision: '11' }), true);
  assert.equal(guest.activeDrags().length, 0);
  const updated = { ...fullCatalog, access_generation: '8', revision: '12' };
  for (const [token, fields] of [['140', { item_id: 'same-id' }],
      ['141', { target_kind: 'zone', target_id: 'same-id' }]]) {
    assert.equal(guest.receiveEvent(toBuf({
      type: 'SPACE_DRAG_EVENT', status: 'granted', peer_id: 'peer-' + token, token, ...fields,
    })), true);
    assert.equal(guest.receivePreview(toU8({
      type: 'SPACE_DRAG_PREVIEW', token, seq: '1', x: '50', y: '25',
    })), true);
  }
  const removedCard = { ...updated, items: updated.items.slice(0, 2) };
  guest.sync(removedCard);
  assert.equal(guest.displayPosition('same-id'), null);
  assert.equal(guest.displayZonePosition('same-id').x, 50);
  assert.deepEqual(guest.activeDrags().map(d => d.token), ['141']);
  guest.sync({ ...removedCard, revision: '13', zones: updated.zones.slice(0, 1) });
  assert.equal(guest.displayZonePosition('same-id'), null);
  assert.equal(guest.activeDrags().length, 0);
  guest.close();
  assert.equal(guest.subscribed(), false);
}

// 6. buildSpaceZoneCommand & createSpaceZoneSender.finishDrag:
//    ECDSA verification, outer drag_token only, invalid token refusal, async races,
//    single-flight lock, 50 ms sync fallback, exact-bytes retry, untouched normal send/move.
{
  const originalCrypto = globalThis.crypto;
  if (!originalCrypto?.subtle) {
    Object.defineProperty(globalThis, 'crypto', { value: webcrypto, configurable: true });
  }
  try {
    const join = await buildSpaceJoin({
      spaceId: sid,
      inviteId: 'inv-1',
      secretB64: Buffer.alloc(32, 0x5a).toString('base64url'),
      nonce: '0'.repeat(64),
      displayName: 'ZoneDragJS',
      pin: '0429',
    });
    const pub = await crypto.subtle.importKey(
      'raw', Buffer.from(join.publicKeyB64, 'base64url'),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'],
    );
    const baseCatalog = runPages([makePage({
      zones: [makeZone('z-1', '18446744073709551614', 100, 100)],
      items: [
        makeItem({ item_id: 'c-1', zone_id: 'z-1', item_revision: '9007199254740993' }),
        makeItem({ item_id: 'loose-1', zone_id: null, item_revision: '5', board_x: 500, board_y: 100 }),
      ],
    })]).snapshots[0];

    // Invalid / missing tokens and non-move actions throw without producing any frame.
    for (const badToken of [undefined, null, '', '0', '01', 2, '9007199254740992']) {
      await assert.rejects(() => buildSpaceZoneCommand(
        join, 'member', baseCatalog,
        { action: 'move_zone', zone_id: 'z-1', world_origin: { x: 1, y: 2 } },
        { dragToken: badToken },
      ));
    }
    await assert.rejects(() => buildSpaceZoneCommand(
      join, 'member', baseCatalog,
      { action: 'rename_zone', zone_id: 'z-1', title: 'Nope' },
      { dragToken: '2' },
    ));
    await assert.rejects(() => buildSpaceZoneCommand(
      join, 'member', baseCatalog,
      { action: 'move_zone', zone_id: 'z-1', world_origin: { x: 10000001, y: 0 } },
      { dragToken: '2' },
    ));

    // Signed bytes exclude drag_token; drag_token lives strictly in outer envelope.
    const builtZone = await buildSpaceZoneCommand(
      join, 'member', baseCatalog,
      { action: 'move_zone', zone_id: 'z-1', world_origin: { x: -120.25, y: 45.5 } },
      { dragToken: '2', expectedZoneRevision: '18446744073709551614' },
    );
    const zoneEnv = decodeJson(builtZone.frame);
    assert.equal(zoneEnv.type, 'SPACE_ZONE_COMMAND');
    assert.equal(zoneEnv.drag_token, '2');
    assert.match(zoneEnv.operation, /"base_item_revision":18446744073709551614,"access_generation":7}/);
    const zoneOp = JSON.parse(zoneEnv.operation);
    assert.equal('drag_token' in zoneOp, false);
    const zoneCanonical = await canonicalOperationBytes({
      ...zoneOp, base_item_revision: '18446744073709551614', access_generation: '7',
    });
    assert.equal(await crypto.subtle.verify(
      { name: 'ECDSA', hash: 'SHA-256' }, pub, Buffer.from(zoneOp.signature_b64, 'base64url'), zoneCanonical,
    ), true);

    // Normal untokenized command & buildSpaceMove unchanged.
    const plainZone = await buildSpaceZoneCommand(
      join, 'member', baseCatalog,
      { action: 'move_zone', zone_id: 'z-1', world_origin: { x: -120.25, y: 45.5 } },
    );
    assert.equal('drag_token' in decodeJson(plainZone.frame), false);
    const plainMove = await buildSpaceMove(join, 'member', baseCatalog.items[1], 550, 120);
    assert.equal('drag_token' in decodeJson(plainMove.frame), false);

    // Sender tests: async signing races, mutual exclusion, 50 ms fallback, exact-bytes retry.
    let currentRole = 'member';
    let zoneDragSub = true;
    let currentCat = baseCatalog;
    const sent = [];
    let refreshes = 0;
    const dc = { readyState: 'open', send: b => sent.push(b) };
    const sender = createSpaceZoneSender({
      getSession: () => join,
      getRole: () => currentRole,
      getChannel: () => dc,
      getMaxMessageSize: () => 65536,
      canSendZoneDrag: () => zoneDragSub,
      syncFallbackMs: 25,
      reader: {
        currentCatalog: () => currentCat,
        canSendZoneCommands: () => currentCat?.zone_commands_version === 1,
        refresh: () => { refreshes += 1; },
      },
    });
    assert.equal(sender.canFinishZoneDrag(), true);
    await assert.rejects(() => sender.finishDrag({ action: 'move_zone', zone_id: 'z-1', world_origin: { x: 1, y: 2 } }, ''));
    assert.equal(sent.length, 0);

    // Async races: role loss, zoneDragSubscribed loss, revision bump, parent change, generation bump.
    for (const mutate of [
      () => { currentRole = 'viewer'; },
      () => { zoneDragSub = false; },
      () => { currentCat = { ...baseCatalog, zones: [makeZone('z-1', '18446744073709551615', 100, 100)] }; },
      () => { currentCat = { ...baseCatalog, items: [makeItem({ item_id: 'c-1', zone_id: null, item_revision: '9007199254740993' }), baseCatalog.items[1]] }; },
      () => { currentCat = { ...baseCatalog, access_generation: '8' }; },
      () => { dc.readyState = 'closed'; },
    ]) {
      currentRole = 'member';
      zoneDragSub = true;
      currentCat = baseCatalog;
      dc.readyState = 'open';
      const origSign = crypto.subtle.sign.bind(crypto.subtle);
      let release;
      const gate = new Promise(r => { release = r; });
      const started = new Promise(r => {
        crypto.subtle.sign = async (...args) => { r(); await gate; return origSign(...args); };
      });
      try {
        const p = sender.finishDrag(
          { action: 'move_canvas_item', item_id: 'c-1', target_world_origin: { x: 140, y: 150 } },
          '5',
          { expectedItemRevision: '9007199254740993', expectedZoneId: 'z-1', expectedZoneRevision: '18446744073709551614' },
        );
        await started;
        mutate();
        release();
        await assert.rejects(p);
        assert.equal(sent.length, 0);
      } finally {
        crypto.subtle.sign = origSign;
      }
    }

    // Happy path with ACK -> 50 ms fallback timer -> catalog publish -> exact-bytes retry preserving drag_token.
    currentRole = 'member';
    zoneDragSub = true;
    currentCat = baseCatalog;
    dc.readyState = 'open';
    const finishP = sender.finishDrag(
      { action: 'move_zone', zone_id: 'z-1', world_origin: { x: 200, y: 210 } },
      '7',
      { expectedZoneRevision: '18446744073709551614' },
    );
    await assert.rejects(() => sender.send({ action: 'rename_zone', zone_id: 'z-1', title: 'Concurrent' }));
    for (let i = 0; i < 50 && sent.length === 0; i++) await new Promise(r => setTimeout(r, 5));
    assert.equal(sent.length, 1);
    const sentFrame = new Uint8Array(sent[0]);
    const sentObj = decodeJson(sentFrame);
    assert.equal(sentObj.drag_token, '7');
    const opId = JSON.parse(sentObj.operation).op_id;
    assert.equal(sender.handleResult({ type: 'SPACE_ZONE_RESULT', id: opId, status: 'applied', revision: '11' }, dc, 64), true);
    await new Promise(r => setTimeout(r, 45));
    assert.ok(refreshes >= 1, 'fallback timer must trigger refresh when delta is delayed');
    sender.onCatalogPublished({ ...baseCatalog, revision: '11' });
    const out = await finishP;
    assert.equal(out.status, 'applied');
    assert.equal(out.synced, true);
    assert.deepEqual(out.prepared.frame, sentFrame);

    // Exact-bytes retry keeps drag_token verbatim.
    const retryP = sender.retry(out.prepared);
    assert.equal(sent.length, 2);
    assert.deepEqual(new Uint8Array(sent[1]), sentFrame);
    assert.equal(decodeJson(sent[1]).drag_token, '7');
    sender.handleResult({ type: 'SPACE_ZONE_RESULT', id: opId, status: 'denied' }, dc, 64);
    assert.equal((await retryP).status, 'denied');
  } finally {
    if (!originalCrypto?.subtle) {
      Object.defineProperty(globalThis, 'crypto', { value: originalCrypto, configurable: true });
    }
  }
}

console.log('PASS: S3.2g web guest zone_drag_version: 1 fixtures, compatibility, collision, drift, races and signing');
