import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash, webcrypto } from 'node:crypto';
import {
  buildSpaceJoin, buildSpaceMove, buildSpaceZoneCommand, canMoveCard, createSpaceZoneSender,
} from '../public/assets/space-join.js';
import { createCatalogReader } from '../public/assets/space-catalog.js';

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

// 10. Shared createCatalogReader zone_commands_version flag matrix.
{
  const toBuf = obj => {
    const bytes = encoder.encode(JSON.stringify(obj));
    return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  };
  const v2Page = (extra = {}) => ({
    type: 'SPACE_CATALOG_SNAPSHOT',
    catalog_version: 2,
    space_id: fixture.catalog.space_id,
    revision: '10',
    access_generation: '7',
    offset: 0,
    space: { title: 'Board', preferred_view: 'board' },
    zones: [],
    items: [{
      item_id: 'c1', author_device_id: 'host', kind: 'note', title: 'Card 1',
      item_revision: '1', access_generation: '7',
      board_x: 0, board_y: 0, board_width: 100, board_height: 60, board_z_index: 1,
    }],
    ...extra,
  });

  // v1 disables zone commands.
  {
    let pub;
    const r = createCatalogReader(() => {}, s => pub = s, fixture.catalog.space_id);
    r.refresh();
    assert.equal(r.canSendZoneCommands(), false);
    r.read(toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT', revision: '1', offset: 0,
      space: { title: 'Board', preferred_view: 'board' }, items: [{ item_id: 'c1' }],
    }));
    assert.equal(pub.zone_commands_version, undefined);
    assert.equal(r.canSendZoneCommands(), false);
  }

  // v2 missing flag and invalid flag types keep read working and disable writes.
  for (const flagValue of [undefined, '1', true, 2, 0, 1.5, null, {}]) {
    let pub;
    const r = createCatalogReader(() => {}, s => pub = s, fixture.catalog.space_id);
    r.refresh();
    const page = v2Page(flagValue === undefined ? {} : { zone_commands_version: flagValue });
    r.read(toBuf(page));
    assert.ok(pub, `Expected read to succeed for flag=${JSON.stringify(flagValue)}`);
    assert.equal(pub.zone_commands_version, undefined);
    assert.equal(r.canSendZoneCommands(), false);
  }

  // Mixed pages ([1, undefined] and [undefined, 1]) disable writes.
  for (const [first, second] of [[1, undefined], [undefined, 1], [1, '1'], [1, true], [1, 2]]) {
    let pub;
    const r = createCatalogReader(() => {}, s => pub = s, fixture.catalog.space_id);
    r.refresh();
    r.read(toBuf(v2Page({
      next: 1,
      ...(first !== undefined ? { zone_commands_version: first } : {}),
    })));
    assert.equal(r.canSendZoneCommands(), false);
    r.read(toBuf(v2Page({
      offset: 1, items: [],
      ...(second !== undefined ? { zone_commands_version: second } : {}),
    })));
    assert.ok(pub);
    assert.equal(r.canSendZoneCommands(), false);
  }

  // All pages === 1 enables writes, stays false while refreshing, resets on offset 0, preserves on replacement.
  {
    const published = [];
    const r = createCatalogReader(() => {}, s => published.push(s), fixture.catalog.space_id);
    r.refresh();
    r.read(toBuf(v2Page({ next: 1, zone_commands_version: 1 })));
    assert.equal(r.canSendZoneCommands(), false, 'Partial snapshot must not enable writes');
    r.read(toBuf(v2Page({ offset: 1, items: [], zone_commands_version: 1 })));
    assert.equal(published.length, 1);
    assert.equal(published[0].zone_commands_version, 1);
    assert.equal(r.canSendZoneCommands(), true);

    // Single-card replacement preserves zone_commands_version: 1.
    r.read(toBuf({
      type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
      replacement: { ...v2Page().items[0], item_revision: '2', title: 'Renamed' },
    }));
    assert.equal(published.length, 2);
    assert.equal(published[1].zone_commands_version, 1);
    assert.equal(r.canSendZoneCommands(), true);

    // Starting a refresh disables writes until the new snapshot finishes.
    r.refresh();
    assert.equal(r.canSendZoneCommands(), false);
    assert.equal(r.currentCatalog(), undefined);

    // Restart with offset:0 without flag clears the previous flag.
    r.read(toBuf(v2Page({ revision: '12', next: 1, zone_commands_version: 1 })));
    r.read(toBuf(v2Page({ revision: '13', offset: 0 })));
    assert.equal(r.canSendZoneCommands(), false);
    assert.equal(published.at(-1).zone_commands_version, undefined);
  }
}
console.log('PASS  createCatalogReader zone_commands_version matrix and replacement preservation');

// 11. createSpaceZoneSender full lifecycle across all 8 actions, races, errors, timeouts, and retry.
{
  const toBuf = obj => {
    const bytes = encoder.encode(JSON.stringify(obj));
    return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  };
  const makeHarness = async ({ role = 'member', maxMessageSize = 65536, timeoutMs = 150, syncFallbackMs = 20 } = {}) => {
    const session = await buildSpaceJoin({
      spaceId: fixture.catalog.space_id,
      inviteId: TEST_INVITE,
      secretB64: TEST_SECRET,
      nonce: 'nonce-sender',
      displayName: 'Sender',
      pin: TEST_PIN,
    });
    const sent = [];
    const requests = [];
    let currentRole = role;
    let activeSession = session;
    let currentMax = maxMessageSize;
    const dc = {
      readyState: 'open',
      send(frame) { sent.push(new Uint8Array(frame)); },
      close() { this.readyState = 'closed'; },
    };
    let activeDc = dc;
    let sender;
    const reader = createCatalogReader(
      frame => requests.push(JSON.parse(decoder.decode(frame))),
      catalog => sender?.onCatalogPublished(catalog),
      fixture.catalog.space_id,
      maxMessageSize,
    );
    sender = createSpaceZoneSender({
      getSession: () => activeSession,
      getRole: () => currentRole,
      getChannel: () => activeDc,
      getMaxMessageSize: () => currentMax,
      reader,
      timeoutMs,
      syncFallbackMs,
    });
    const publishSnapshot = (extra = {}) => {
      reader.refresh();
      const base = clone(fixture.catalog);
      reader.read(toBuf({
        type: 'SPACE_CATALOG_SNAPSHOT',
        catalog_version: 2,
        zone_commands_version: 1,
        space_id: base.space_id,
        revision: extra.revision ?? '10',
        access_generation: extra.access_generation ?? base.access_generation,
        offset: 0,
        space: { title: 'Board', preferred_view: 'board' },
        zones: extra.zones ?? base.zones,
        items: extra.items ?? base.items,
        ...(extra.extra ?? {}),
      }));
    };
    const emitResult = (obj, source = dc, overrideBytes) => {
      const raw = overrideBytes ?? encoder.encode(JSON.stringify(obj));
      return sender.handleResult(obj, source, raw.byteLength);
    };
    return {
      session, dc, sent, requests, reader, sender, publishSnapshot, emitResult,
      setRole: v => { currentRole = v; },
      setSession: v => { activeSession = v; },
      setChannel: v => { activeDc = v; },
      setMax: v => { currentMax = v; },
    };
  };

  // All 8 actions succeed through sender with applied + catalog sync.
  {
    const h = await makeHarness();
    h.publishSnapshot({ revision: '10' });
    let rev = 10n;
    const commands = [
      { action: 'create_zone', zone_id: 'zone-new', title: 'New', board_position: { x: 0, y: 0, width: 100, height: 80, z_index: 1 } },
      { action: 'rename_zone', zone_id: 'zone-alpha', title: 'Alpha 2' },
      { action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 5, y: 6 } },
      { action: 'put_item_in_zone', item_id: 'note-unzoned', target_zone_id: 'zone-alpha' },
      { action: 'transfer_item_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-alpha', target_zone_id: 'zone-beta' },
      { action: 'extract_item_from_zone', item_id: 'note-in-alpha', source_zone_id: 'zone-alpha' },
      { action: 'move_canvas_item', item_id: 'note-unzoned', target_world_origin: { x: 1, y: 2 } },
      { action: 'dissolve_zone', zone_id: 'zone-alpha' },
    ];
    for (const cmd of commands) {
      rev += 1n;
      const pending = h.sender.send(cmd);
      assert.equal(h.sender.canSend(), false);
      // Wait for async signing + send.
      while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
      const frame = h.sent.pop();
      const env = JSON.parse(decoder.decode(frame));
      const op = JSON.parse(env.operation);
      assert.equal(env.type, 'SPACE_ZONE_COMMAND');
      assert.equal(op.action, cmd.action);
      // Ignore invalid / foreign / wrong-channel / oversized results before real ACK.
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: 'other-id', status: 'applied', revision: String(rev) }), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(rev) }, {}), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied' }), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: Number(rev) }), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'denied', revision: String(rev) }), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'unknown', revision: String(rev) }), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(rev) }, h.dc, new Uint8Array(513)), false);
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'applied', revision: String(rev) }), true);
      // Second duplicate ACK while awaiting sync is ignored.
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: op.op_id, status: 'duplicate', revision: String(rev) }), false);
      h.publishSnapshot({ revision: String(rev) });
      const out = await pending;
      assert.equal(out.status, 'applied');
      assert.equal(out.revision, String(rev));
      assert.equal(out.synced, true);
      assert.equal(h.sender.canSend(), true);
    }
  }

  // Viewer cannot send.
  {
    const h = await makeHarness({ role: 'viewer' });
    h.publishSnapshot({ revision: '1' });
    assert.equal(h.sender.canSend(), false);
    await assert.rejects(() => h.sender.send({ action: 'dissolve_zone', zone_id: 'zone-alpha' }));
  }

  // Foreign rename/dissolve returns denied without revision and leaves model intact.
  {
    const h = await makeHarness();
    h.publishSnapshot({ revision: '20' });
    for (const cmd of [
      { action: 'rename_zone', zone_id: 'zone-alpha', title: 'Hijack' },
      { action: 'dissolve_zone', zone_id: 'zone-alpha' },
    ]) {
      const p = h.sender.send(cmd);
      while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
      const id = JSON.parse(JSON.parse(decoder.decode(h.sent.pop())).operation).op_id;
      const reqCountBefore = h.requests.length;
      assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id, status: 'denied' }), true);
      const out = await p;
      assert.equal(out.status, 'denied');
      assert.equal(out.revision, undefined);
      assert.equal(out.synced, true);
      assert.equal(h.requests.length, reqCountBefore);
    }
  }

  // Large UInt64 ACK + missed SPACE_CATALOG_CHANGED triggers fallback refresh.
  {
    const h = await makeHarness({ syncFallbackMs: 15, timeoutMs: 300 });
    h.publishSnapshot({ revision: OVER_SAFE });
    const p = h.sender.send({ action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 1, y: 2 } });
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    const id = JSON.parse(JSON.parse(decoder.decode(h.sent.pop())).operation).op_id;
    const reqBefore = h.requests.length;
    assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id, status: 'applied', revision: UINT64_MAX }), true);
    await new Promise(r => setTimeout(r, 35));
    assert(h.requests.length > reqBefore, 'Expected fallback refresh when SPACE_CATALOG_CHANGED is missed');
    h.reader.read(toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
      space_id: fixture.catalog.space_id, revision: UINT64_MAX, access_generation: '7',
      offset: 0, space: { title: 'Board', preferred_view: 'board' },
      zones: fixture.catalog.zones, items: fixture.catalog.items,
    }));
    const out = await p;
    assert.equal(out.status, 'applied');
    assert.equal(out.revision, UINT64_MAX);
    assert.equal(out.synced, true);
  }

  // SPACE_CATALOG_CHANGED / snapshot reaching target revision BEFORE ACK resolves immediately.
  {
    const h = await makeHarness();
    h.publishSnapshot({ revision: '10' });
    const p = h.sender.send({ action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 1, y: 2 } });
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    const id = JSON.parse(JSON.parse(decoder.decode(h.sent.pop())).operation).op_id;
    h.publishSnapshot({ revision: '11' });
    assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id, status: 'applied', revision: '11' }), true);
    const out = await p;
    assert.equal(out.status, 'applied');
    assert.equal(out.revision, '11');
    assert.equal(out.synced, true);
  }

  // Conflict triggers refresh and returns conflict without auto-retry.
  {
    const h = await makeHarness();
    h.publishSnapshot({ revision: '10' });
    const p = h.sender.send({ action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 3, y: 4 } });
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    const id = JSON.parse(JSON.parse(decoder.decode(h.sent.pop())).operation).op_id;
    const reqBefore = h.requests.length;
    assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id, status: 'conflict', revision: '12' }), true);
    const out = await p;
    assert.equal(out.status, 'conflict');
    assert.equal(out.revision, '12');
    assert.equal(out.synced, false);
    assert.equal(h.sent.length, 0, 'Must not auto-retry on conflict');
    assert(h.requests.length > reqBefore, 'Must refresh catalog on conflict');
  }

  // Single-flight, SCTP cap, timeout, disconnect unknown + explicit retry on same vs new identity/generation.
  {
    const h = await makeHarness({ timeoutMs: 30, syncFallbackMs: 10 });
    h.publishSnapshot({ revision: '10' });
    h.setMax(100);
    await assert.rejects(() => h.sender.send({ action: 'dissolve_zone', zone_id: 'zone-alpha' }));
    h.setMax(65536);

    const p1 = h.sender.send({ action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 9, y: 9 } });
    await assert.rejects(() => h.sender.send({ action: 'dissolve_zone', zone_id: 'zone-alpha' }));
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    const originalFrame = h.sent.pop();
    const timedOut = await p1;
    assert.equal(timedOut.status, 'timeout');
    assert.equal(timedOut.synced, false);
    // Timeout triggered refresh(); complete the snapshot before next send.
    h.reader.read(toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
      space_id: fixture.catalog.space_id, revision: '10', access_generation: '7',
      offset: 0, space: { title: 'Board', preferred_view: 'board' },
      zones: fixture.catalog.zones, items: fixture.catalog.items,
    }));

    // Disconnect before ACK yields unknown.
    const p2 = h.sender.send({ action: 'rename_zone', zone_id: 'zone-alpha', title: 'RetryMe' });
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    const retryFrame = h.sent.pop();
    h.sender.reset();
    const unk = await p2;
    assert.equal(unk.status, 'unknown');
    assert.equal(unk.synced, false);

    // Explicit retry on same identity/generation resends exact bytes & id and accepts duplicate.
    h.publishSnapshot({ revision: '10' });
    const pRetry = h.sender.retry(unk.prepared);
    assert.equal(h.sent.length, 1);
    assert.deepEqual(h.sent.pop(), retryFrame);
    assert.notDeepEqual(retryFrame, originalFrame);
    const reqBefore = h.requests.length;
    assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id: unk.prepared.id, status: 'duplicate', revision: '11' }), true);
    assert(h.requests.length > reqBefore, 'Duplicate below revision must refresh');
    h.reader.read(toBuf({
      type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2, zone_commands_version: 1,
      space_id: fixture.catalog.space_id, revision: '11', access_generation: '7',
      offset: 0, space: { title: 'Board', preferred_view: 'board' },
      zones: fixture.catalog.zones, items: fixture.catalog.items,
    }));
    const dupOut = await pRetry;
    assert.equal(dupOut.status, 'duplicate');
    assert.equal(dupOut.revision, '11');
    assert.equal(dupOut.synced, true);

    // Retry rejected when generation changes.
    h.publishSnapshot({ revision: '12', access_generation: '8' });
    await assert.rejects(() => h.sender.retry(unk.prepared));

    // Retry rejected on a new session identity.
    h.publishSnapshot({ revision: '13', access_generation: '8' });
    const otherSession = await buildSpaceJoin({
      spaceId: fixture.catalog.space_id, inviteId: TEST_INVITE, secretB64: TEST_SECRET,
      nonce: 'nonce-other', displayName: 'Other', pin: TEST_PIN,
    });
    h.setSession(otherSession);
    await assert.rejects(() => h.sender.retry(unk.prepared));
  }

  // isBusy() lifecycle and mutual exclusion with SPACE_MOVE (via getSession returning null while movePending).
  {
    const h = await makeHarness({ timeoutMs: 30, syncFallbackMs: 10 });
    h.publishSnapshot({ revision: '10' });
    assert.equal(h.sender.isBusy(), false);

    // Signing error releases isBusy().
    await assert.rejects(() => h.sender.send({ action: 'dissolve_zone', zone_id: 'missing-zone' }));
    assert.equal(h.sender.isBusy(), false);

    // dc.send error releases isBusy().
    const origSend = h.dc.send;
    h.dc.send = () => { throw new Error('boom'); };
    await assert.rejects(() => h.sender.send({ action: 'dissolve_zone', zone_id: 'zone-alpha' }));
    assert.equal(h.sender.isBusy(), false);
    h.dc.send = origSend;

    // Pending signing + ACK + post-ACK sync keeps isBusy() true until settled.
    const p = h.sender.send({ action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 1, y: 2 } });
    assert.equal(h.sender.isBusy(), true);
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    assert.equal(h.sender.isBusy(), true);
    const id = JSON.parse(JSON.parse(decoder.decode(h.sent.pop())).operation).op_id;
    assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id, status: 'applied', revision: '11' }), true);
    assert.equal(h.sender.isBusy(), true, 'Still busy while awaiting catalog sync');
    h.publishSnapshot({ revision: '11' });
    const out = await p;
    assert.equal(out.synced, true);
    assert.equal(h.sender.isBusy(), false);

    // retry() marks isBusy() true until denied / reset releases it.
    const pr = h.sender.retry(out.prepared);
    assert.equal(h.sender.isBusy(), true);
    h.sender.reset();
    assert.equal((await pr).status, 'unknown');
    assert.equal(h.sender.isBusy(), false);

    // Simulated movePending (getSession -> null) blocks canSend(), send(), and retry().
    h.publishSnapshot({ revision: '11' });
    h.setSession(null);
    assert.equal(h.sender.canSend(), false);
    await assert.rejects(() => h.sender.send({ action: 'dissolve_zone', zone_id: 'zone-alpha' }));
    await assert.rejects(() => h.sender.retry(out.prepared));
    h.setSession(h.session);
    assert.equal(h.sender.canSend(), true);
  }

  // Delta arriving after ACK cancels the 50 ms sync fallback timer (0 SPACE_SYNC_REQUEST even past 100 ms).
  {
    const h = await makeHarness({ syncFallbackMs: 50, timeoutMs: 500 });
    h.publishSnapshot({ revision: '10' });
    const reqBefore = h.requests.length;
    const p = h.sender.send({ action: 'move_zone', zone_id: 'zone-alpha', world_origin: { x: 42, y: -13 } });
    while (h.sent.length === 0) await new Promise(r => setTimeout(r, 1));
    const id = JSON.parse(JSON.parse(decoder.decode(h.sent.pop())).operation).op_id;
    assert.equal(h.emitResult({ type: 'SPACE_ZONE_RESULT', id, status: 'applied', revision: '11' }), true);
    const zone = fixture.catalog.zones.find(z => z.zone_id === 'zone-alpha');
    const children = fixture.catalog.items.filter(i => i.zone_id === 'zone-alpha');
    const dx = 42 - zone.board_x;
    const dy = -13 - zone.board_y;
    h.reader.read(encoder.encode(JSON.stringify({
      type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
      zone_delta: {
        version: 1, kind: 'move_zone', access_generation: fixture.catalog.access_generation,
        zone_id: 'zone-alpha', base_zone_revision: zone.revision,
        zone_revision: String(BigInt(zone.revision) + 1n),
        board_x: 42, board_y: -13,
        items: children.map(i => ({ item_id: i.item_id, board_x: i.board_x + dx, board_y: i.board_y + dy })),
      },
    })).buffer);
    const out = await p;
    assert.equal(out.status, 'applied');
    assert.equal(out.synced, true);
    await new Promise(r => setTimeout(r, 110));
    assert.equal(h.requests.length, reqBefore, '50 ms ACK fallback timer must stay cancelled after delta apply');
  }
}
console.log('PASS  createSpaceZoneSender lifecycle, races, denial, duplicate, conflict, timeout, and retry');

// ---------------------------------------------------------------------------
// Portable zone_delta v1 vectors + 50 ms ACK timer cancellation + recovery.
// ---------------------------------------------------------------------------
{
  const toBuf = obj => encoder.encode(JSON.stringify(obj)).buffer;
  const dv = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/zone-delta-vectors.json', import.meta.url), 'utf8'));
  const loadSnapshot = (reader, base, spaceId = dv.space_id) => {
    const pages = [];
    const allZones = base.zones;
    const allItems = base.items;
    let offset = 0;
    while (offset < allZones.length) {
      const chunk = allZones.slice(offset, offset + 200);
      const nextOffset = offset + chunk.length;
      const hasMore = nextOffset < allZones.length + allItems.length;
      pages.push({
        type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
        zone_commands_version: base.zone_commands_version,
        space_id: spaceId, revision: base.revision, access_generation: base.access_generation,
        space: base.space, offset, zones: chunk, items: [],
        ...(hasMore ? { next: nextOffset } : {}),
      });
      offset = nextOffset;
    }
    let itemIdx = 0;
    if (allItems.length === 0 && pages.length === 0) {
      pages.push({
        type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
        zone_commands_version: base.zone_commands_version,
        space_id: spaceId, revision: base.revision, access_generation: base.access_generation,
        space: base.space, offset: 0, zones: [], items: [],
      });
    }
    while (itemIdx < allItems.length) {
      const chunk = allItems.slice(itemIdx, itemIdx + 200);
      const nextOffset = offset + chunk.length;
      const hasMore = itemIdx + chunk.length < allItems.length;
      pages.push({
        type: 'SPACE_CATALOG_SNAPSHOT', catalog_version: 2,
        zone_commands_version: base.zone_commands_version,
        space_id: spaceId, revision: base.revision, access_generation: base.access_generation,
        space: base.space, offset, zones: [], items: chunk,
        ...(hasMore ? { next: nextOffset } : {}),
      });
      offset = nextOffset;
      itemIdx += chunk.length;
    }
    reader.refresh();
    for (const p of pages) reader.read(toBuf(p));
  };

  for (const vec of dv.valid) {
    let base = structuredClone(vec.base_snapshot);
    let changes = vec.changes ? structuredClone(vec.changes) : [];
    let expectedZones = vec.expected_zones;
    let expectedItems = vec.expected_items;
    let expectedRev = vec.expected_revision;
    if (vec.generated_child_count) {
      const tpl = base.child_template;
      const zone = base.zones[0];
      const locals = [];
      for (let i = 0; i < vec.generated_child_count; i++) {
        const lx = 10 + (i % 10) * tpl.local_x_step;
        const ly = 15 + Math.floor(i / 10) * tpl.local_y_step;
        locals.push({ id: `${tpl.prefix}${i}`, lx, ly });
        base.items.push({
          item_id: `${tpl.prefix}${i}`, author_device_id: 'host-a', kind: 'note',
          title: `Card ${i}`, zone_id: zone.zone_id,
          item_revision: String(BigInt(zone.revision) + BigInt(i)),
          access_generation: base.access_generation,
          board_x: zone.board_x + lx, board_y: zone.board_y + ly,
          board_width: tpl.width, board_height: tpl.height, board_z_index: tpl.z_index_base + i,
        });
      }
      delete base.child_template;
      let rev = BigInt(base.revision);
      let zRev = BigInt(zone.revision);
      for (const origin of vec.move_origins) {
        const nextRev = rev + 1n;
        const nextZRev = zRev + 1n;
        changes.push({
          type: 'SPACE_CATALOG_CHANGED', base: String(rev), revision: String(nextRev),
          zone_delta: {
            version: 1, kind: 'move_zone', access_generation: base.access_generation,
            zone_id: zone.zone_id, base_zone_revision: String(zRev), zone_revision: String(nextZRev),
            board_x: origin.x, board_y: origin.y,
            items: locals.map(l => ({ item_id: l.id, board_x: origin.x + l.lx, board_y: origin.y + l.ly })),
          },
        });
        rev = nextRev;
        zRev = nextZRev;
      }
      const last = vec.move_origins.at(-1);
      expectedRev = String(rev);
      expectedZones = [{ ...zone, revision: String(zRev), board_x: last.x, board_y: last.y }];
      expectedItems = base.items.map(it => {
        const loc = locals.find(l => l.id === it.item_id);
        return loc
          ? { item_id: it.item_id, board_x: last.x + loc.lx, board_y: last.y + loc.ly, item_revision: it.item_revision, zone_id: it.zone_id }
          : { item_id: it.item_id, board_x: it.board_x, board_y: it.board_y, item_revision: it.item_revision, zone_id: it.zone_id ?? null };
      });
    }

    const reqs = [];
    const pubs = [];
    const reader = createCatalogReader(f => reqs.push(JSON.parse(decoder.decode(f))), s => pubs.push(s), dv.space_id);
    loadSnapshot(reader, base);
    const reqAfterLoad = reqs.length;
    const pubAfterLoad = pubs.length;
    for (const ch of changes) reader.read(toBuf(ch));
    assert.equal(reqs.length, reqAfterLoad, `${vec.name}: must issue 0 SPACE_SYNC_REQUEST on valid zone_delta`);
    assert.equal(pubs.length, pubAfterLoad + changes.length, `${vec.name}: must publish 1 snapshot per delta`);
    assert.equal(reader.canSendZoneCommands(), true, `${vec.name}: must preserve zone_commands_version`);

    // Compare field-by-field against a fresh full snapshot at expectedRev.
    const actual = pubs.at(-1);
    assert.equal(actual.revision, expectedRev, `${vec.name}: revision`);
    assert.equal(actual.zones.length, expectedZones.length, `${vec.name}: zone count`);
    for (const ez of expectedZones) {
      const az = actual.zones.find(z => z.zone_id === ez.zone_id);
      assert.deepEqual(az, ez, `${vec.name}: zone ${ez.zone_id}`);
    }
    assert.equal(actual.items.length, expectedItems.length, `${vec.name}: item count`);
    for (const ei of expectedItems) {
      const ai = actual.items.find(i => i.item_id === ei.item_id);
      assert.ok(ai, `${vec.name}: missing item ${ei.item_id}`);
      assert.equal(ai.board_x, ei.board_x, `${vec.name}: item ${ei.item_id} x`);
      assert.equal(ai.board_y, ei.board_y, `${vec.name}: item ${ei.item_id} y`);
      assert.equal(ai.item_revision, ei.item_revision, `${vec.name}: item ${ei.item_id} revision`);
      assert.equal(ai.zone_id ?? null, ei.zone_id, `${vec.name}: item ${ei.item_id} zone_id`);
    }
  }

  for (const fc of dv.fallback_cases) {
    const reqs = [];
    const pubs = [];
    const reader = createCatalogReader(f => reqs.push(JSON.parse(decoder.decode(f))), s => pubs.push(s), dv.space_id);
    loadSnapshot(reader, dv.fallback_base_snapshot);
    const reqBefore = reqs.length;
    const pubBefore = pubs.length;
    const snapBefore = structuredClone(pubs.at(-1));
    reader.read(toBuf(fc.change));
    assert.equal(pubs.length, pubBefore, `${fc.name}: must NOT mutate or publish`);
    assert.deepEqual(reader.currentCatalog(), fc.expect_refresh ? undefined : snapBefore, `${fc.name}: snapshot integrity`);
    if (fc.expect_refresh) {
      assert.equal(reqs.length, reqBefore + 1, `${fc.name}: must trigger fallback refresh`);
      assert.equal(reqs.at(-1).type, 'SPACE_SYNC_REQUEST');
    } else {
      assert.equal(reqs.length, reqBefore, `${fc.name}: stale/duplicate must be ignored`);
    }
  }

  // Delta <-> replacement alternation preserves exact state without snapshot reload.
  {
    const reqs = [];
    const pubs = [];
    const reader = createCatalogReader(f => reqs.push(JSON.parse(decoder.decode(f))), s => pubs.push(s), dv.space_id);
    loadSnapshot(reader, dv.fallback_base_snapshot);
    const reqAfterLoad = reqs.length;
    reader.read(toBuf({
      type: 'SPACE_CATALOG_CHANGED', base: '10', revision: '11',
      zone_delta: {
        version: 1, kind: 'move_zone', access_generation: '7', zone_id: 'z-a',
        base_zone_revision: '2', zone_revision: '3', board_x: 150, board_y: 250,
        items: [{ item_id: 'a-1', board_x: 170, board_y: 270 }, { item_id: 'a-2', board_x: 290, board_y: 270 }],
      },
    }));
    reader.read(toBuf({
      type: 'SPACE_CATALOG_CHANGED', base: '11', revision: '12',
      replacement: {
        ...dv.fallback_base_snapshot.items.find(i => i.item_id === 'loose-1'),
        item_revision: '7', title: 'Loose Edited', board_x: 50, board_y: 60,
      },
    }));
    reader.read(toBuf({
      type: 'SPACE_CATALOG_CHANGED', base: '12', revision: '13',
      zone_delta: {
        version: 1, kind: 'move_zone', access_generation: '7', zone_id: 'z-a',
        base_zone_revision: '3', zone_revision: '4', board_x: -10, board_y: 20,
        items: [{ item_id: 'a-1', board_x: 10, board_y: 40 }, { item_id: 'a-2', board_x: 130, board_y: 40 }],
      },
    }));
    assert.equal(reqs.length, reqAfterLoad, 'alternating zone_delta and replacement needs 0 sync requests');
    const final = pubs.at(-1);
    assert.equal(final.revision, '13');
    assert.equal(final.zones.find(z => z.zone_id === 'z-a').board_x, -10);
    assert.equal(final.items.find(i => i.item_id === 'loose-1').title, 'Loose Edited');
    assert.equal(final.items.find(i => i.item_id === 'loose-1').board_x, 50);
    assert.equal(final.items.find(i => i.item_id === 'a-1').board_x, 10);
    assert.equal(reader.canSendZoneCommands(), true);
  }
}
console.log('PASS  zone_delta v1 portable vectors, alternation, and 50 ms ACK timer cancellation');
