import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash, webcrypto } from 'node:crypto';
import {
  buildSpaceJoin, buildSpaceMove, buildSpaceZoneCommand, canMoveCard,
} from '../public/assets/space-join.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const fixture = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/zone-command-vectors.json', import.meta.url), 'utf8'));
const clone = value => structuredClone(value);

const TEST_PIN = '0429';
const TEST_INVITE = 'invite-ephemeral-vector';
const TEST_SECRET = Buffer.alloc(32, 0x5a).toString('base64url');
const UINT64_MAX = '18446744073709551615';
const OVER_SAFE = '9007199254740993';
const OVER_UINT64 = '18446744073709551616';

const ZONE_LEVEL_ACTIONS = new Set(['create_zone', 'rename_zone', 'move_zone', 'dissolve_zone']);
const ALLOWED_OP_KEYS = new Set([
  'op_id', 'space_id', 'author_device_id', 'action', 'target_item_id',
  'created_at_ms', 'payload_json', 'signature_b64', 'base_item_revision', 'access_generation',
]);

// Parse top-level raw JSON field tokens without passing integers through Number.
function parseTopLevelRawFields(jsonText) {
  assert.equal(jsonText[0], '{');
  assert.equal(jsonText[jsonText.length - 1], '}');
  const fields = new Map();
  let i = 1;
  const skipWs = () => {
    while (i < jsonText.length && /\s/.test(jsonText[i])) i++;
  };
  const readString = () => {
    assert.equal(jsonText[i], '"');
    const start = i++;
    while (i < jsonText.length) {
      const ch = jsonText[i++];
      if (ch === '\\') i++;
      else if (ch === '"') return jsonText.slice(start, i);
    }
    throw new Error('Unterminated JSON string');
  };
  const readValue = () => {
    skipWs();
    const start = i;
    const ch = jsonText[i];
    if (ch === '"') return readString();
    if (ch === '{' || ch === '[') {
      let depth = 0;
      while (i < jsonText.length) {
        const c = jsonText[i];
        if (c === '"') readString();
        else {
          if (c === '{' || c === '[') depth++;
          else if (c === '}' || c === ']') {
            depth--;
            i++;
            if (depth === 0) return jsonText.slice(start, i);
            continue;
          }
          i++;
        }
      }
      throw new Error('Unterminated compound value');
    }
    while (i < jsonText.length && jsonText[i] !== ',' && jsonText[i] !== '}') i++;
    return jsonText.slice(start, i).trim();
  };
  skipWs();
  if (jsonText[i] === '}') return fields;
  while (i < jsonText.length) {
    skipWs();
    const key = JSON.parse(readString());
    skipWs();
    assert.equal(jsonText[i++], ':');
    const rawValue = readValue();
    assert(!fields.has(key), `Duplicate JSON key ${key}`);
    fields.set(key, rawValue);
    skipWs();
    const sep = jsonText[i++];
    if (sep === '}') return fields;
    assert.equal(sep, ',');
  }
  throw new Error('Unterminated JSON object');
}

function assertRawUint64Field(rawFields, key, expectedDigits) {
  assert(rawFields.has(key), `Missing raw JSON field ${key}`);
  const raw = rawFields.get(key);
  assert.match(raw, /^(0|[1-9]\d{0,19})$/, `${key} must be an unquoted decimal integer`);
  assert.equal(raw, expectedDigits, `${key} exact digits mismatch`);
}

async function verifySignature(publicKeyB64, signatureB64, bytes) {
  const key = await webcrypto.subtle.importKey(
    'raw', Buffer.from(publicKeyB64, 'base64url'),
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify'],
  );
  return webcrypto.subtle.verify(
    { name: 'ECDSA', hash: 'SHA-256' }, key, Buffer.from(signatureB64, 'base64url'), bytes,
  );
}

async function verifyFrame({ id, frame }, join, expected) {
  assert(frame instanceof Uint8Array);
  assert(frame.byteLength <= 4096, `Frame too large: ${frame.byteLength}`);
  const text = decoder.decode(frame);
  assert(!text.includes(TEST_PIN));
  assert(!text.includes(TEST_INVITE));
  assert(!text.includes(TEST_SECRET));
  assert(!text.includes(join.proof));

  const envelope = JSON.parse(text);
  assert.deepEqual(Object.keys(envelope).sort(), ['operation', 'type']);
  assert.equal(envelope.type, expected.envelope_type);
  assert.equal(typeof envelope.operation, 'string');

  const rawOp = parseTopLevelRawFields(envelope.operation);
  for (const key of rawOp.keys()) {
    assert(ALLOWED_OP_KEYS.has(key), `Unexpected op key ${key}`);
  }
  assert(!rawOp.has('sequence'), 'Guest frame must not include sequence');

  const op = JSON.parse(envelope.operation);
  assert.equal(op.op_id, id);
  assert.equal(op.space_id, expected.space_id);
  assert.equal(op.author_device_id, join.deviceId);
  assert.equal(op.action, expected.action);
  assertRawUint64Field(rawOp, 'base_item_revision', expected.base_item_revision);
  assertRawUint64Field(rawOp, 'access_generation', expected.access_generation);
  assert(Number.isSafeInteger(op.created_at_ms) && op.created_at_ms > 0);
  assert.equal(typeof op.signature_b64, 'string');
  assert(op.signature_b64.length > 0);

  if (ZONE_LEVEL_ACTIONS.has(expected.action)) {
    assert(!rawOp.has('target_item_id'), `${expected.action} must omit target_item_id`);
    assert.equal(expected.target_item_id, null);
  } else {
    assert.equal(op.target_item_id, expected.target_item_id);
  }

  assert.equal(op.payload_json, expected.payload_json);
  const rawPayload = parseTopLevelRawFields(op.payload_json);
  assert(!rawPayload.has('author_device_id'), 'payload_json must not contain author_device_id');
  for (const [key, digits] of Object.entries(expected.payload_revisions)) {
    assertRawUint64Field(rawPayload, key, digits);
  }

  // Re-sending uses the exact saved bytes unchanged.
  const resent = new Uint8Array(frame);
  assert.deepEqual(resent, frame);

  // Independently verify canonical operation bytes and ECDSA P-256 signature.
  const payloadHash = createHash('sha256').update(op.payload_json, 'utf8').digest('hex');
  const canonical = Buffer.from('DownDone-Space-Op-v1\0' + [
    op.op_id, op.space_id, op.author_device_id, rawOp.get('base_item_revision'),
    op.action, op.target_item_id ?? '', rawOp.get('access_generation'),
    op.created_at_ms, payloadHash,
  ].join('|'), 'utf8');
  assert(await verifySignature(join.publicKeyB64, op.signature_b64, canonical),
    `Invalid signature for ${expected.action}`);

  return { envelope, op, rawOp, rawPayload };
}

const join = await buildSpaceJoin({
  spaceId: fixture.catalog.space_id,
  inviteId: TEST_INVITE,
  secretB64: TEST_SECRET,
  nonce: 'nonce-ephemeral',
  displayName: 'Zone Tester',
  pin: TEST_PIN,
});

// 1. All 10 portable vectors covering all 8 actions and optional origins.
for (const vector of fixture.vectors) {
  const result = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), clone(vector.command));
  await verifyFrame(result, join, vector.expected);
}
console.log('PASS  All 10 portable vectors across 8 zone actions and signatures');

// 2. null vs omitted target_world_origin produce identical payloads without the key.
for (const command of [
  { action: 'put_item_in_zone', item_id: 'note-unzoned', target_zone_id: 'zone-alpha', target_world_origin: null },
  { action: 'transfer_item_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-alpha', target_zone_id: 'zone-beta', target_world_origin: null },
  { action: 'extract_item_from_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-alpha', target_world_origin: null },
]) {
  const withNull = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), command);
  const { target_world_origin, ...without } = command;
  const withOmitted = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), without);
  const nullOp = JSON.parse(JSON.parse(decoder.decode(withNull.frame)).operation);
  const omittedOp = JSON.parse(JSON.parse(decoder.decode(withOmitted.frame)).operation);
  assert.equal(nullOp.payload_json, omittedOp.payload_json);
  assert(!('target_world_origin' in JSON.parse(nullOp.payload_json)));
}
console.log('PASS  Optional target_world_origin null matches omitted field');

// 3. Strict UInt64 boundaries: 0, 2^53+1, UInt64.max; reject overflow and malformed values.
{
  const maxCatalog = clone(fixture.catalog);
  maxCatalog.access_generation = UINT64_MAX;
  maxCatalog.zones[0].revision = UINT64_MAX;
  maxCatalog.zones[1].revision = OVER_SAFE;
  maxCatalog.items[0].access_generation = UINT64_MAX;
  maxCatalog.items[0].item_revision = '0';
  maxCatalog.items[1].access_generation = UINT64_MAX;
  maxCatalog.items[1].item_revision = UINT64_MAX;

  const transfer = await buildSpaceZoneCommand(join, 'member', maxCatalog, {
    action: 'transfer_item_zone',
    item_id: 'note-in-alpha',
    source_zone_id: 'zone-alpha',
    target_zone_id: 'zone-beta',
  });
  await verifyFrame(transfer, join, {
    envelope_type: 'SPACE_ZONE_COMMAND',
    space_id: maxCatalog.space_id,
    action: 'transfer_item_zone',
    target_item_id: 'note-in-alpha',
    base_item_revision: UINT64_MAX,
    access_generation: UINT64_MAX,
    payload_json: `{"source_zone_id":"zone-alpha","base_source_zone_revision":${UINT64_MAX},"target_zone_id":"zone-beta","base_target_zone_revision":${OVER_SAFE}}`,
    payload_revisions: {
      base_source_zone_revision: UINT64_MAX,
      base_target_zone_revision: OVER_SAFE,
    },
  });

  const zeroRevPut = await buildSpaceZoneCommand(join, 'member', maxCatalog, {
    action: 'put_item_in_zone',
    item_id: 'note-unzoned',
    target_zone_id: 'zone-alpha',
  });
  await verifyFrame(zeroRevPut, join, {
    envelope_type: 'SPACE_ZONE_COMMAND',
    space_id: maxCatalog.space_id,
    action: 'put_item_in_zone',
    target_item_id: 'note-unzoned',
    base_item_revision: '0',
    access_generation: UINT64_MAX,
    payload_json: `{"target_zone_id":"zone-alpha","base_target_zone_revision":${UINT64_MAX}}`,
    payload_revisions: { base_target_zone_revision: UINT64_MAX },
  });

  for (const bad of [OVER_UINT64, '-1', '01', '1.5', '1e5', 4, '1,"x":2', '']) {
    const badGen = clone(fixture.catalog);
    badGen.access_generation = bad;
    await assert.rejects(buildSpaceZoneCommand(join, 'member', badGen, {
      action: 'dissolve_zone', zone_id: 'zone-alpha',
    }));
    const badZone = clone(fixture.catalog);
    badZone.zones[0].revision = bad;
    await assert.rejects(buildSpaceZoneCommand(join, 'member', badZone, {
      action: 'dissolve_zone', zone_id: 'zone-alpha',
    }));
    const badItem = clone(fixture.catalog);
    badItem.items[0].item_revision = bad;
    await assert.rejects(buildSpaceZoneCommand(join, 'member', badItem, {
      action: 'move_canvas_item', item_id: 'note-unzoned', target_world_origin: { x: 0, y: 0 },
    }));
  }
  const zeroZone = clone(fixture.catalog);
  zeroZone.zones[0].revision = '0';
  await assert.rejects(buildSpaceZoneCommand(join, 'member', zeroZone, {
    action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 0, y: 0 },
  }));
}
console.log('PASS  Strict UInt64 bounds (0, 2^53+1, UInt64.max) and overflow rejections');

// 4. Unicode, quotes, tabs, JSON-injection attempts, negative fractional coords, and -0.
{
  const injectionTitle = 'Зона\t"a","base_zone_revision":999,"author_device_id":"evil"\\日本語🎉';
  const res = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), {
    action: 'rename_zone',
    zone_id: 'zone-alpha',
    title: injectionTitle,
  });
  const op = JSON.parse(JSON.parse(decoder.decode(res.frame)).operation);
  const parsed = JSON.parse(op.payload_json);
  assert.deepEqual(Object.keys(parsed).sort(), ['base_zone_revision', 'title', 'zone_id']);
  assert.equal(parsed.base_zone_revision, 3);
  assert.equal(parsed.title, injectionTitle);

  const negZero = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), {
    action: 'move_zone',
    zone_id: 'zone-alpha',
    world_origin: { x: -0, y: -999.75 },
  });
  const negOp = JSON.parse(JSON.parse(decoder.decode(negZero.frame)).operation);
  assert.equal(negOp.payload_json, '{"zone_id":"zone-alpha","base_zone_revision":3,"world_origin":{"x":0,"y":-999.75}}');

  const maxTitle = 'a'.repeat(256);
  const ok256 = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), {
    action: 'rename_zone', zone_id: 'zone-alpha', title: maxTitle,
  });
  assert.equal(JSON.parse(JSON.parse(JSON.parse(decoder.decode(ok256.frame)).operation).payload_json).title, maxTitle);
}
console.log('PASS  Unicode, escaping, JSON-injection safety, 256-byte title, and negative coords');

// 5. Pre-await snapshot isolation: mutate inputs synchronously after calling.
{
  const mutableJoin = await buildSpaceJoin({
    spaceId: fixture.catalog.space_id,
    inviteId: TEST_INVITE,
    secretB64: TEST_SECRET,
    nonce: 'nonce-mutate',
    displayName: 'Mutator',
    pin: TEST_PIN,
  });
  const mutableCatalog = clone(fixture.catalog);
  const mutableCommand = {
    action: 'move_zone',
    zone_id: 'zone-alpha',
    world_origin: { x: 11.5, y: -22.25 },
  };
  const promise = buildSpaceZoneCommand(mutableJoin, 'member', mutableCatalog, mutableCommand);
  mutableJoin.spaceId = 'tampered-space';
  mutableJoin.deviceId = 'tampered-device';
  mutableCatalog.access_generation = '999';
  mutableCatalog.zones[0].revision = '999';
  mutableCommand.zone_id = 'zone-beta';
  mutableCommand.world_origin.x = 7777;

  const built = await promise;
  const restoredJoin = { ...mutableJoin, spaceId: fixture.catalog.space_id, deviceId: '' };
  const decodedOp = JSON.parse(JSON.parse(decoder.decode(built.frame)).operation);
  restoredJoin.deviceId = decodedOp.author_device_id;
  assert.notEqual(decodedOp.author_device_id, 'tampered-device');
  await verifyFrame(built, restoredJoin, {
    envelope_type: 'SPACE_ZONE_COMMAND',
    space_id: fixture.catalog.space_id,
    action: 'move_zone',
    target_item_id: null,
    base_item_revision: '3',
    access_generation: '7',
    payload_json: '{"zone_id":"zone-alpha","base_zone_revision":3,"world_origin":{"x":11.5,"y":-22.25}}',
    payload_revisions: { base_zone_revision: '3' },
  });
}
console.log('PASS  Pre-await snapshot isolation against concurrent input mutation');

// 6. Forged extra fields on command and nested points/frames cannot override signed data.
{
  const forged = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), {
    action: 'transfer_item_zone',
    item_id: 'note-in-alpha',
    source_zone_id: 'zone-alpha',
    target_zone_id: 'zone-beta',
    target_world_origin: { x: 10, y: 20, extra: 'nope', author_device_id: 'evil' },
    base_item_revision: '999999',
    base_zone_revision: '999999',
    base_source_zone_revision: '999999',
    base_target_zone_revision: '999999',
    expected_zone_id: 'zone-beta',
    author_device_id: 'evil-author',
    space_id: 'evil-space',
    access_generation: '999',
    sequence: 42,
    op_id: 'op-forged',
  });
  await verifyFrame(forged, join, {
    envelope_type: 'SPACE_ZONE_COMMAND',
    space_id: fixture.catalog.space_id,
    action: 'transfer_item_zone',
    target_item_id: 'note-in-alpha',
    base_item_revision: OVER_SAFE.slice(0, -1) + '5',
    access_generation: '7',
    payload_json: '{"source_zone_id":"zone-alpha","base_source_zone_revision":3,"target_zone_id":"zone-beta","base_target_zone_revision":9007199254740993,"target_world_origin":{"x":10,"y":20}}',
    payload_revisions: {
      base_source_zone_revision: '3',
      base_target_zone_revision: OVER_SAFE,
    },
  });
  assert.notEqual(forged.id, 'op-forged');

  const forgedFrame = await buildSpaceZoneCommand(join, 'member', clone(fixture.catalog), {
    action: 'create_zone',
    zone_id: 'zone-clean',
    title: 'Clean',
    board_position: { x: 0, y: 0, width: 100, height: 100, z_index: 1, extra: true },
  });
  const parsedFrame = JSON.parse(JSON.parse(JSON.parse(decoder.decode(forgedFrame.frame)).operation).payload_json);
  assert.deepEqual(Object.keys(parsedFrame.board_position).sort(), ['height', 'width', 'x', 'y', 'z_index']);
}
console.log('PASS  Forged/extra fields ignored on command and nested geometry');

// 7. Rejection cases.
const expectReject = async (label, cat, cmd, role = 'member', session = join) => {
  await assert.rejects(() => buildSpaceZoneCommand(session, role, cat, cmd), label);
};
const cat = () => clone(fixture.catalog);

await expectReject('viewer role', cat(), { action: 'dissolve_zone', zone_id: 'zone-alpha' }, 'viewer');
await expectReject('organizer role', cat(), { action: 'dissolve_zone', zone_id: 'zone-alpha' }, 'organizer');
await expectReject('unregistered session', cat(), { action: 'dissolve_zone', zone_id: 'zone-alpha' }, 'member', {
  spaceId: fixture.catalog.space_id, deviceId: 'dev-unreg',
});
await expectReject('catalog v1', { ...cat(), catalog_version: 1 }, { action: 'dissolve_zone', zone_id: 'zone-alpha' });
await expectReject('missing catalog_version', { ...cat(), catalog_version: undefined }, { action: 'dissolve_zone', zone_id: 'zone-alpha' });
await expectReject('wrong space_id', { ...cat(), space_id: 'other-space' }, { action: 'dissolve_zone', zone_id: 'zone-alpha' });
await expectReject('unknown action', cat(), { action: 'delete_zone', zone_id: 'zone-alpha' });
await expectReject('missing item', cat(), { action: 'move_canvas_item', item_id: 'missing', target_world_origin: { x: 0, y: 0 } });
{
  const deletedCat = cat();
  deletedCat.items[0].deleted = true;
  await expectReject('deleted item', deletedCat, { action: 'put_item_in_zone', item_id: 'note-unzoned', target_zone_id: 'zone-alpha' });
}
{
  const wrongGenItem = cat();
  wrongGenItem.items[0].access_generation = '8';
  await expectReject('item generation mismatch', wrongGenItem, { action: 'move_canvas_item', item_id: 'note-unzoned', target_world_origin: { x: 0, y: 0 } });
}
{
  const unpositioned = cat();
  delete unpositioned.items[0].board_x;
  await expectReject('unpositioned item', unpositioned, { action: 'move_canvas_item', item_id: 'note-unzoned', target_world_origin: { x: 0, y: 0 } });
}
await expectReject('duplicate zone create', cat(), {
  action: 'create_zone', zone_id: 'zone-alpha', title: 'Dup', board_position: { x: 0, y: 0, width: 10, height: 10, z_index: 0 },
});
await expectReject('unknown zone rename', cat(), { action: 'rename_zone', zone_id: 'missing', title: 'Hi' });
await expectReject('unknown zone move', cat(), { action: 'move_zone', zone_id: 'missing', world_origin: { x: 0, y: 0 } });
await expectReject('unknown zone dissolve', cat(), { action: 'dissolve_zone', zone_id: 'missing' });
await expectReject('unknown target put', cat(), { action: 'put_item_in_zone', item_id: 'note-unzoned', target_zone_id: 'missing' });
{
  const danglingCat = cat();
  danglingCat.items[1].zone_id = 'ghost-zone';
  await expectReject('dangling item.zone_id', danglingCat, { action: 'move_canvas_item', item_id: 'note-in-alpha', target_world_origin: { x: 0, y: 0 } });
}
await expectReject('put already zoned item', cat(), { action: 'put_item_in_zone', item_id: 'note-in-alpha', target_zone_id: 'zone-beta' });
await expectReject('transfer unzoned item', cat(), { action: 'transfer_item_zone', item_id: 'note-unzoned', source_zone_id: 'zone-alpha', target_zone_id: 'zone-beta' });
await expectReject('transfer wrong source', cat(), { action: 'transfer_item_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-beta', target_zone_id: 'zone-alpha' });
await expectReject('same-zone transfer', cat(), { action: 'transfer_item_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-alpha', target_zone_id: 'zone-alpha' });
await expectReject('extract unzoned item', cat(), { action: 'extract_item_from_zone', item_id: 'note-unzoned', source_zone_id: 'zone-alpha' });
await expectReject('extract wrong source', cat(), { action: 'extract_item_from_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-beta' });

for (const badId of ['', '   ', 'bad|id', 'bad\0id', 'bad\nid', 'bad\x7fid', 'z'.repeat(129)]) {
  await expectReject(`bad zone_id ${JSON.stringify(badId)}`, cat(), {
    action: 'create_zone', zone_id: badId, title: 'Ok', board_position: { x: 0, y: 0, width: 10, height: 10, z_index: 0 },
  });
}
for (const badTitle of ['', '   ', 'a\0b', 'a\x07b', 'я'.repeat(129)]) {
  await expectReject(`bad title ${JSON.stringify(badTitle)}`, cat(), {
    action: 'rename_zone', zone_id: 'zone-alpha', title: badTitle,
  });
}
for (const badCoord of [NaN, Infinity, -Infinity, '10', null]) {
  await expectReject(`bad origin x ${String(badCoord)}`, cat(), {
    action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: badCoord, y: 0 },
  });
  await expectReject(`bad target_world_origin ${String(badCoord)}`, cat(), {
    action: 'put_item_in_zone', item_id: 'note-unzoned', target_zone_id: 'zone-alpha', target_world_origin: { x: 0, y: badCoord },
  });
}
for (const badPos of [
  { x: 0, y: 0, width: 0, height: 10, z_index: 0 },
  { x: 0, y: 0, width: -5, height: 10, z_index: 0 },
  { x: 0, y: 0, width: 10, height: 0, z_index: 0 },
  { x: 0, y: 0, width: 10, height: NaN, z_index: 0 },
  { x: 0, y: 0, width: 10, height: 10, z_index: 1.5 },
]) {
  await expectReject('bad board_position', cat(), {
    action: 'create_zone', zone_id: 'zone-bad-pos', title: 'Bad', board_position: badPos,
  });
}
console.log('PASS  All role, catalog, membership, ID, title, coordinate, and geometry rejections');

// 8. Moving a zone with 100 cards produces one compact frame without child item IDs.
{
  const bigCat = clone(fixture.catalog);
  bigCat.zones.push({
    zone_id: 'zone-big', title: 'Big Zone', revision: '12',
    board_x: 0, board_y: 0, board_width: 1200, board_height: 800, board_z_index: 0,
  });
  for (let i = 0; i < 100; i++) {
    bigCat.items.push({
      item_id: `child-card-${i}`, author_device_id: 'host-vector', kind: 'note',
      title: `Card ${i}`, zone_id: 'zone-big', item_revision: '1', access_generation: '7',
      board_x: i * 10, board_y: i * 5, board_width: 100, board_height: 60, board_z_index: i,
    });
  }
  const moved = await buildSpaceZoneCommand(join, 'member', bigCat, {
    action: 'move_zone', zone_id: 'zone-big', world_origin: { x: 42.5, y: -17.25 },
  });
  assert(moved.frame.byteLength < 600, `Expected compact frame, got ${moved.frame.byteLength} bytes`);
  const text = decoder.decode(moved.frame);
  assert(!text.includes('child-card-'), 'move_zone frame must not list child items');
  await verifyFrame(moved, join, {
    envelope_type: 'SPACE_ZONE_COMMAND',
    space_id: bigCat.space_id,
    action: 'move_zone',
    target_item_id: null,
    base_item_revision: '12',
    access_generation: '7',
    payload_json: '{"zone_id":"zone-big","base_zone_revision":12,"world_origin":{"x":42.5,"y":-17.25}}',
    payload_revisions: { base_zone_revision: '12' },
  });
}
console.log('PASS  Moving a zone with 100 cards emits one compact frame without child items');

// 9. Regression: buildSpaceMove still works for unzoned cards and rejects zoned cards.
{
  const unzoned = fixture.catalog.items[0];
  const zoned = fixture.catalog.items[1];
  assert(canMoveCard('member', unzoned));
  assert(!canMoveCard('member', zoned));
  const legacy = await buildSpaceMove(join, 'member', unzoned, 55.25, -12.5);
  assert(legacy.frame.byteLength <= 4096);
  const env = JSON.parse(decoder.decode(legacy.frame));
  assert.equal(env.type, 'SPACE_MOVE');
  const legacyOp = JSON.parse(env.operation);
  assert.equal(legacyOp.action, 'move_item');
  assert.equal(legacyOp.target_item_id, unzoned.item_id);
  await assert.rejects(() => buildSpaceMove(join, 'member', zoned, 0, 0));
}
console.log('PASS  Legacy buildSpaceMove outside zones still works');
