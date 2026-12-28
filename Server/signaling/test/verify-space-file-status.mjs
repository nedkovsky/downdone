import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import http from 'node:http';
import { createSignalingServer } from '../src/server.mjs';
import { createCatalogReader } from '../public/assets/space-catalog.js';
import {
  FILE_STATUS_LIMITS,
  FILE_STATUS_TYPES,
  buildDeltaFrames,
  computeSnapshotPageRanges,
  createFileStatusClientStore,
  createFileStatusGuest,
  decodeDeltaFrame,
  decodeInvalidateFrame,
  decodeReportFrame,
  decodeSessionFrame,
  decodeSnapshotFrame,
  decodeSubscribeFrame,
  encodeDeltaFrame,
  encodeInvalidateFrame,
  encodeReportFrame,
  encodeSessionFrame,
  encodeSnapshotFrame,
  encodeSubscribeFrame,
  packInvalidateFrames,
  packReportFrames,
  peekFileStatusMessageType,
  runBoundedVerifications,
  toLiveFileStatus,
} from '../public/assets/space-file-status.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const toBuf = (obj) => {
  const bytes = encoder.encode(JSON.stringify(obj));
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
};
const decodeJson = (bytes) => JSON.parse(decoder.decode(bytes));

const vectors = JSON.parse(
  readFileSync(new URL('../../../fixtures/stage7/space-file-status-vectors.json', import.meta.url), 'utf8'),
);

// 1. Verify protocol constants match fixture verbatim.
assert.equal(FILE_STATUS_LIMITS.protocolVersion, vectors.protocol.capability_value);
for (const [jsonKey, jsKey] of [
  ['max_frame_bytes', 'maxFrameBytes'],
  ['max_control_frame_bytes', 'maxControlFrameBytes'],
  ['max_invalidate_frame_bytes', 'maxInvalidateFrameBytes'],
  ['max_report_items_per_frame', 'maxReportItemsPerFrame'],
  ['max_entries_per_frame', 'maxEntriesPerFrame'],
  ['max_removed_ids_per_frame', 'maxRemovedIdsPerFrame'],
  ['max_subscriber_queue_frames', 'maxSubscriberQueueFrames'],
  ['max_subscriber_queue_bytes', 'maxSubscriberQueueBytes'],
  ['transport_high_water_bytes', 'transportHighWaterBytes'],
  ['max_guest_pending_deltas', 'maxGuestPendingDeltas'],
  ['max_snapshot_resync_retries', 'maxSnapshotResyncRetries'],
  ['max_snapshot_pages', 'maxSnapshotPages'],
  ['max_concurrent_owner_verifications', 'maxConcurrentOwnerVerifications'],
  ['max_total_snapshot_entries', 'maxTotalSnapshotEntries'],
  ['max_timestamp_ms', 'maxTimestampMs'],
]) {
  assert.equal(FILE_STATUS_LIMITS[jsKey], vectors.protocol.limits[jsonKey], `limit mismatch: ${jsKey}`);
}

// 2. Verify snapshot_capabilities vectors via real createCatalogReader.
for (const vec of vectors.snapshot_capabilities) {
  const snapshots = [];
  const reader = createCatalogReader(
    () => {},
    (snap) => snapshots.push(snap),
    'sp-cap',
  );
  reader.refresh();
  const totalPages = vec.pages.length;
  for (let i = 0; i < totalPages; i += 1) {
    const p = vec.pages[i];
    const isV2 = p.catalog_version === 2;
    const page = {
      type: 'SPACE_CATALOG_SNAPSHOT',
      revision: '1',
      offset: i,
      space: { title: 'Cap', preferred_view: 'board' },
      items: [{
        item_id: `itm-${i}`,
        author_device_id: 'dev-1',
        title: `Item ${i}`,
        kind: 'note',
        ...(isV2 ? { item_revision: '1', access_generation: '1' } : {}),
      }],
      ...(isV2 ? { catalog_version: 2, space_id: 'sp-cap', access_generation: '1', zones: [] } : {}),
      ...(i + 1 < totalPages ? { next: i + 1 } : {}),
    };
    if (Object.prototype.hasOwnProperty.call(p, 'file_status_version')) {
      page.file_status_version = p.file_status_version;
    }
    reader.read(toBuf(page));
  }
  assert.equal(snapshots.length, 1, vec.label);
  assert.equal(
    snapshots[0].file_status_version === 1,
    vec.supportsFileStatus,
    `capability mismatch: ${vec.label}`,
  );
}

// Verify offset-0 restart resets capability flag, and replacement / zone_delta preserve it.
{
  const snapshots = [];
  const reader = createCatalogReader(() => {}, (s) => snapshots.push(s), 'sp-restart');
  reader.refresh();
  const baseV2 = (overrides = {}) => ({
    type: 'SPACE_CATALOG_SNAPSHOT',
    catalog_version: 2,
    file_status_version: 1,
    space_id: 'sp-restart',
    access_generation: '5',
    revision: '10',
    offset: 0,
    space: { title: 'Restart', preferred_view: 'board' },
    zones: [{
      zone_id: 'z-1', title: 'Zone 1', revision: '1',
      board_x: 10, board_y: 20, board_width: 300, board_height: 200, board_z_index: 1,
    }],
    items: [],
    next: 1,
    ...overrides,
  });
  // Start with file_status_version: 1 on rev 10, then restart with offset 0 on rev 11 without flag -> disabled.
  reader.read(toBuf(baseV2()));
  reader.read(toBuf(baseV2({
    revision: '11',
    file_status_version: undefined,
    zones: [{
      zone_id: 'z-1', title: 'Zone 1', revision: '1',
      board_x: 10, board_y: 20, board_width: 300, board_height: 200, board_z_index: 1,
    }],
    items: [{
      item_id: 'c-1', author_device_id: 'dev-1', title: 'Card', kind: 'note',
      item_revision: '1', access_generation: '5', zone_id: 'z-1',
      board_x: 20, board_y: 30, board_width: 100, board_height: 80, board_z_index: 2,
    }],
    next: undefined,
  })));
  assert.equal(snapshots[0].file_status_version, undefined);

  // New snapshot rev 12 with flag -> enabled, then preserved across replacement and zone_delta.
  reader.refresh();
  reader.read(toBuf(baseV2({
    revision: '12',
    items: [
      {
        item_id: 'c-1', author_device_id: 'dev-1', title: 'Card', kind: 'note',
        item_revision: '1', access_generation: '5', zone_id: 'z-1',
        board_x: 20, board_y: 30, board_width: 100, board_height: 80, board_z_index: 2,
      },
      {
        item_id: 'loose-1', author_device_id: 'dev-1', title: 'Loose', kind: 'note',
        item_revision: '1', access_generation: '5',
        board_x: 400, board_y: 20, board_width: 100, board_height: 80, board_z_index: 3,
      },
    ],
    next: undefined,
  })));
  assert.equal(snapshots[1].file_status_version, 1);

  reader.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED',
    base: '12',
    revision: '13',
    replacement: {
      item_id: 'loose-1', author_device_id: 'dev-1', title: 'Loose updated', kind: 'note',
      item_revision: '2', access_generation: '5',
      board_x: 420, board_y: 25, board_width: 100, board_height: 80, board_z_index: 3,
    },
  }));
  assert.equal(snapshots[2].file_status_version, 1);

  reader.read(toBuf({
    type: 'SPACE_CATALOG_CHANGED',
    base: '13',
    revision: '14',
    zone_delta: {
      version: 1, kind: 'move_zone', access_generation: '5',
      zone_id: 'z-1', base_zone_revision: '1', zone_revision: '2',
      board_x: 50, board_y: 60,
      items: [{ item_id: 'c-1', board_x: 60, board_y: 70 }],
    },
  }));
  assert.equal(snapshots[3].file_status_version, 1);

  // Note text containing SPACE_FILE_STATUS_SNAPSHOT must NOT be intercepted by peekFileStatusMessageType.
  const trickyCatalog = toBuf(baseV2({
    revision: '15',
    items: [{
      item_id: 'note-tricky', author_device_id: 'dev-1', title: 'Tricky',
      kind: 'note', note_text: '{"type":"SPACE_FILE_STATUS_SNAPSHOT","evil":true}',
      item_revision: '1', access_generation: '5',
    }],
    next: undefined,
  }));
  assert.equal(peekFileStatusMessageType(trickyCatalog), null);
  reader.refresh();
  reader.read(trickyCatalog);
  assert.equal(snapshots[4].items[0].note_text, '{"type":"SPACE_FILE_STATUS_SNAPSHOT","evil":true}');
}

// 3. Verify all 6 wire frame vector sections.
for (const [section, decoderFn] of [
  ['subscribe_frames', decodeSubscribeFrame],
  ['session_frames', decodeSessionFrame],
  ['report_frames', decodeReportFrame],
  ['invalidate_frames', decodeInvalidateFrame],
  ['status_snapshot_frames', decodeSnapshotFrame],
  ['status_delta_frames', decodeDeltaFrame],
]) {
  for (const vec of vectors[section]) {
    const raw = toBuf(vec.frame);
    const decoded = decoderFn(raw);
    assert.equal(decoded !== null, vec.valid, `${section}: ${vec.label}`);
  }
}

// Verify extra strict edge cases: NUL byte, invalid UTF-8, oversized, UInt64 > 2^53, checked_at_ms types, forbidden fields.
{
  const validSub = encodeSubscribeFrame('9007199254740993');
  assert.ok(validSub);
  assert.equal(decodeSubscribeFrame(validSub)?.access_generation, '9007199254740993');
  assert.equal(decodeSubscribeFrame(new Uint8Array([...validSub, 0])), null);
  assert.equal(decodeSubscribeFrame(new Uint8Array([0xff, 0xfe])), null);
  assert.equal(decodeSubscribeFrame(encoder.encode(' '.repeat(513) + '{}')), null);

  assert.equal(encodeReportFrame({
    space_id: 'sp-1', access_generation: '1', check_session_id: 'fchk-1',
    reports: [{ item_id: 'f1', content_version: 'v1', check_sequence: '1', health: 'available', checked_at_ms: 1.5 }],
  }), null);
  assert.equal(encodeReportFrame({
    space_id: 'sp-1', access_generation: '1', check_session_id: 'fchk-1',
    reports: [{ item_id: 'f1', content_version: 'v1', check_sequence: '1', health: 'available', checked_at_ms: FILE_STATUS_LIMITS.maxTimestampMs + 1 }],
  }), null);
  assert.equal(encodeReportFrame({
    space_id: 'sp-1', access_generation: '1', check_session_id: 'fchk-1',
    reports: [{ item_id: 'f1', content_version: 'v1', check_sequence: '1', health: 'available', checked_at_ms: '100' }],
  }), null);
  assert.equal(encodeReportFrame({
    space_id: 'sp-1', access_generation: '1', check_session_id: 'fchk-1',
    reports: [{ item_id: 'f1', content_version: 'v1', check_sequence: '1', health: 'available', checked_at_ms: -1 }],
  }), null);

  // Every forbidden public field rejected in snapshot and delta entries.
  for (const field of vectors.protocol.forbidden_public_fields) {
    const snap = {
      type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: 'sp-1',
      access_generation: '1', snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 1,
      entries: [{
        item_id: 'f1', content_version: 'v1', effective_availability: 'available',
        verification_state: 'verified', reason: 'available', [field]: 'leaked',
      }],
    };
    assert.equal(decodeSnapshotFrame(toBuf(snap)), null, `snapshot leaked ${field}`);
    const delta = {
      type: FILE_STATUS_TYPES.DELTA, file_status_version: 1, space_id: 'sp-1',
      access_generation: '1', base_status_seq: '1', status_seq: '2',
      entries: [{
        item_id: 'f1', content_version: 'v1', effective_availability: 'available',
        verification_state: 'verified', reason: 'available', [field]: 'leaked',
      }],
      removed_item_ids: [],
    };
    assert.equal(decodeDeltaFrame(toBuf(delta)), null, `delta leaked ${field}`);
  }

  // canStartTransfer is ALWAYS false even for verified available entries.
  const live = toLiveFileStatus({
    item_id: 'f1', content_version: 'v1', effective_availability: 'available',
    verification_state: 'verified', reason: 'available',
  });
  assert.equal(live.isOriginalVerified, true);
  assert.equal(live.canStartTransfer, false);

  // UInt64 max roundtrip on session, report, invalidate, snapshot, delta.
  assert.ok(encodeSessionFrame({ space_id: 'sp', access_generation: '18446744073709551615', check_session_id: 'fchk-max' }));
  assert.equal(encodeDeltaFrame({
    space_id: 'sp', access_generation: '1', base_status_seq: '18446744073709551615',
    status_seq: '18446744073709551615', entries: [], removed_item_ids: ['a'],
  }), null);
  assert.ok(encodeDeltaFrame({
    space_id: 'sp', access_generation: '1', base_status_seq: '18446744073709551614',
    status_seq: '18446744073709551615', entries: [], removed_item_ids: ['a'],
  }));
}

// 4. Client apply sequences from shared fixture.
for (const seq of vectors.client_apply_sequences) {
  const store = createFileStatusClientStore(seq.space_id);
  store.beginGeneration(seq.access_generation, {});
  for (const step of seq.steps) {
    if (step.op === 'snapshot_page') {
      const entry = {
        item_id: step.item_id,
        content_version: 'v1',
        effective_availability: step.availability,
        verification_state: step.verification_state,
        reason: step.reason,
        ...(step.failed_health ? { failed_health: step.failed_health } : {}),
      };
      const res = store.applySnapshotPage({
        type: FILE_STATUS_TYPES.SNAPSHOT,
        file_status_version: 1,
        space_id: seq.space_id,
        access_generation: seq.access_generation,
        snapshot_id: step.snapshot_id,
        status_seq: step.status_seq,
        page_index: step.page_index,
        total_pages: step.total_pages,
        entries: [entry],
      });
      assert.equal(res.kind, step.expected, `${seq.id}: snapshot_page`);
    } else if (step.op === 'delta') {
      const entry = {
        item_id: step.item_id,
        content_version: 'v1',
        effective_availability: step.availability,
        verification_state: step.verification_state,
        reason: step.reason,
        ...(step.failed_health ? { failed_health: step.failed_health } : {}),
      };
      const res = store.applyDelta({
        type: FILE_STATUS_TYPES.DELTA,
        file_status_version: 1,
        space_id: seq.space_id,
        access_generation: seq.access_generation,
        base_status_seq: step.base_status_seq,
        status_seq: step.status_seq,
        entries: [entry],
        removed_item_ids: [],
      });
      assert.equal(res.kind, step.expected, `${seq.id}: delta`);
    } else if (step.op === 'assert_status') {
      const st = store.status(step.item_id);
      assert.ok(st, `${seq.id}: missing status for ${step.item_id}`);
      assert.equal(st.effectiveAvailability, step.expected_availability);
      assert.equal(st.verificationState, step.expected_state);
      assert.equal(st.canStartTransfer, false);
    }
  }
}

// 5. S4.2a Codex review regressions.
{
  // 257 long IDs packed within 512 and 8192 byte budgets with zero dropped items.
  const longItems = Array.from({ length: 257 }, (_, i) => ({
    item_id: `file-${i}-${'a'.repeat(48)}`,
    min_check_sequence: '18446744073709551615',
  }));
  for (const budget of [512, 8192]) {
    const frames = packInvalidateFrames({
      spaceId: 'space',
      accessGeneration: '2',
      checkSessionId: 'fchk-1',
      items: longItems,
      maxFrameBytes: budget,
    });
    assert.ok(frames && frames.length > 0, `expected invalidate frames for budget ${budget}`);
    const decodedItems = [];
    for (const f of frames) {
      assert.ok(f.byteLength <= budget, `frame exceeded budget ${budget}: ${f.byteLength}`);
      const d = decodeInvalidateFrame(f, budget);
      assert.ok(d, `failed decoding invalidate frame at budget ${budget}`);
      decodedItems.push(...d.items);
    }
    assert.deepEqual(decodedItems, longItems, `lost/corrupted invalidate items at budget ${budget}`);
  }

  // packReportFrames respects count (<= 128) and byte budget.
  const reports = Array.from({ length: 200 }, (_, i) => ({
    item_id: `rep-${i}-${'x'.repeat(32)}`,
    content_version: 'v1',
    check_sequence: String(i + 1),
    health: 'available',
    checked_at_ms: 1735400000000,
    binding_fingerprint: 'a'.repeat(64),
  }));
  const reportFrames = packReportFrames({
    spaceId: 'space', accessGeneration: '2', checkSessionId: 'fchk-1', reports, maxFrameBytes: 4096,
  });
  assert.ok(reportFrames && reportFrames.length >= 2);
  let totalReports = 0;
  for (const rf of reportFrames) {
    assert.ok(rf.byteLength <= 4096);
    const dr = decodeReportFrame(rf, 4096);
    assert.ok(dr);
    totalReports += dr.reports.length;
  }
  assert.equal(totalReports, 200);

  // Older generation cannot pin obsolete version; higher snapshot_id with lower status_seq cannot roll back.
  const guarded = createFileStatusClientStore('space');
  guarded.beginGeneration('2', { f: 'v2' });
  guarded.beginGeneration('1', { f: 'v1' });
  const makeSnap = (id, seq) => ({
    type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: 'space',
    access_generation: '2', snapshot_id: id, status_seq: seq, page_index: 0, total_pages: 1,
    entries: [{
      item_id: 'f', content_version: 'v2', effective_availability: 'available',
      verification_state: 'verified', reason: 'available',
    }],
  });
  assert.equal(guarded.applySnapshotPage(makeSnap('1', '8')).kind, 'completed');
  assert.equal(guarded.status('f')?.reason, 'available');
  guarded.discardForResync();
  assert.deepEqual(Object.keys(guarded.allStatuses()), []);
  assert.equal(guarded.applySnapshotPage(makeSnap('2', '7')).kind, 'ignored');
  assert.deepEqual(Object.keys(guarded.allStatuses()), []);
  assert.equal(guarded.applySnapshotPage(makeSnap('3', '9')).kind, 'completed');
  assert.equal(guarded.status('f')?.reason, 'available');

  // Pending delta cap at 64 triggers needs_resync.
  const deltaCapStore = createFileStatusClientStore('space');
  deltaCapStore.beginGeneration('1', {});
  deltaCapStore.applySnapshotPage({
    type: FILE_STATUS_TYPES.SNAPSHOT, file_status_version: 1, space_id: 'space',
    access_generation: '1', snapshot_id: '1', status_seq: '1', page_index: 0, total_pages: 2,
    entries: [],
  });
  for (let i = 0; i < 64; i += 1) {
    assert.equal(deltaCapStore.applyDelta({
      type: FILE_STATUS_TYPES.DELTA, file_status_version: 1, space_id: 'space',
      access_generation: '1', base_status_seq: String(i + 1), status_seq: String(i + 2),
      entries: [], removed_item_ids: [`r-${i}`],
    }).kind, 'incomplete');
  }
  assert.equal(deltaCapStore.applyDelta({
    type: FILE_STATUS_TYPES.DELTA, file_status_version: 1, space_id: 'space',
    access_generation: '1', base_status_seq: '65', status_seq: '66',
    entries: [], removed_item_ids: ['r-overflow'],
  }).kind, 'needs_resync');

  // Malformed snapshot/delta triggers immediate hide + bounded 3-retry resync then fail-closed reset.
  const sentSubs = [];
  const events = [];
  let open = true;
  const guest = createFileStatusGuest({
    spaceId: 'space',
    current: () => open,
    sendControl: (f) => { sentSubs.push(decodeJson(f)); return true; },
    onEvent: (e) => events.push(e),
  });
  const cat = {
    revision: '1', space: { title: 'S', preferred_view: 'board' }, items: [], zones: [],
    catalog_version: 2, file_status_version: 1, space_id: 'space', access_generation: '3',
  };
  assert.equal(guest.sync(cat), true);
  assert.equal(sentSubs.length, 1);
  // Apply valid snapshot seq=5.
  assert.equal(guest.receiveFrame(encodeSnapshotFrame({
    space_id: 'space', access_generation: '3', snapshot_id: '1', status_seq: '5',
    page_index: 0, total_pages: 1,
    entries: [{ item_id: 'f1', content_version: 'v1', effective_availability: 'available', verification_state: 'verified', reason: 'available' }],
  })), true);
  assert.equal(guest.fileStatus('f1')?.isOriginalVerified, true);
  // Corrupt delta -> immediate hide + retry 1.
  guest.receiveFrame(toBuf({ type: FILE_STATUS_TYPES.DELTA, bad: true }));
  assert.equal(guest.fileStatus('f1'), null);
  assert.equal(sentSubs.length, 2);
  // Retry 2 & 3, then fail-closed reset on 4th malformed frame.
  guest.receiveFrame(toBuf({ type: FILE_STATUS_TYPES.SNAPSHOT, bad: true }));
  assert.equal(sentSubs.length, 3);
  guest.receiveFrame(toBuf({ type: FILE_STATUS_TYPES.DELTA, bad: true }));
  assert.equal(sentSubs.length, 4);
  guest.receiveFrame(toBuf({ type: FILE_STATUS_TYPES.DELTA, bad: true }));
  assert.equal(sentSubs.length, 4);
  assert.equal(guest.subscribed(), false);
  // Close prevents late frame from restoring availability.
  guest.close('requester_access_denied');
  open = true;
  guest.receiveFrame(encodeSnapshotFrame({
    space_id: 'space', access_generation: '3', snapshot_id: '2', status_seq: '10',
    page_index: 0, total_pages: 1,
    entries: [{ item_id: 'f1', content_version: 'v1', effective_availability: 'available', verification_state: 'verified', reason: 'available' }],
  }));
  assert.equal(guest.fileStatus('f1'), null);

  // computeSnapshotPageRanges & buildDeltaFrames respect byte budgets & UInt64.
  const entries = Array.from({ length: 250 }, (_, i) => ({
    item_id: `f-${i}`, content_version: 'v1', effective_availability: 'available',
    verification_state: 'verified', reason: 'available',
  }));
  const ranges = computeSnapshotPageRanges({
    spaceId: 'space', accessGeneration: '1', snapshotId: '1', statusSeq: '1', entries, maxFrameBytes: 4096,
  });
  assert.ok(ranges && ranges.length >= 2);
  assert.equal(ranges.reduce((sum, r) => sum + (r.end - r.start), 0), 250);
  const deltas = buildDeltaFrames({
    spaceId: 'space', accessGeneration: '1', startSeq: '9007199254740992',
    entries: entries.slice(0, 50), removedItemIds: ['old-1', 'old-2'], maxFrameBytes: 2048,
  });
  assert.ok(deltas && deltas.frames.length >= 2);
  assert.equal(BigInt(deltas.endSeq), 9007199254740992n + BigInt(deltas.frames.length));

  // runBoundedVerifications enforces concurrency cap <= 4.
  let active = 0;
  let peak = 0;
  const out = await runBoundedVerifications([1, 2, 3, 4, 5, 6, 7, 8], 10, async (x) => {
    active += 1;
    if (active > peak) peak = active;
    await new Promise((r) => setTimeout(r, 5));
    active -= 1;
    return x * 2;
  });
  assert.ok(peak <= 4);
  assert.equal(out.length, 8);
}

// 6. Verify signaling server serves /assets/space-file-status.js cleanly under ALLOWED_ASSETS.
{
  const server = createSignalingServer({ iceServers: [] });
  const { port } = await server.start(0, '127.0.0.1');
  try {
    const res = await new Promise((resolve, reject) => {
      const req = http.get({ host: '127.0.0.1', port, path: '/assets/space-file-status.js' }, (r) => {
        const chunks = [];
        r.on('data', (c) => chunks.push(c));
        r.on('end', () => resolve({ status: r.statusCode, headers: r.headers, body: Buffer.concat(chunks).toString('utf8') }));
      });
      req.on('error', reject);
    });
    assert.equal(res.status, 200);
    assert.equal(res.headers['content-type'], 'application/javascript; charset=utf-8');
    assert.match(res.body, /export function createFileStatusGuest/);
  } finally {
    await server.stop();
  }
}

console.log('PASS verify-space-file-status: vectors, regressions, bounds, note non-interception, asset serving');
