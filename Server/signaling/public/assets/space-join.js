const sessionKeys = new WeakMap();
const utf8 = new TextEncoder();

function base64url(bytes) {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function sessionSigningKey(request) {
  return sessionKeys.get(request);
}

export async function buildSpaceJoin({ spaceId, inviteId, secretB64, nonce, displayName, pin, remember = false }) {
  if (typeof pin !== 'string' || !/^[0-9]{4}$/.test(pin)) throw new Error('Invalid PIN format');
  if (typeof displayName !== 'string' || !displayName.trim() || displayName.length > 80) {
    throw new Error('Invalid display name');
  }
  if (typeof spaceId !== 'string' || !/^[\w-]{8,128}$/.test(spaceId) ||
      typeof inviteId !== 'string' || !/^[\w-]{4,128}$/.test(inviteId) ||
      typeof nonce !== 'string' || !/^[\w-]{1,128}$/.test(nonce) ||
      typeof secretB64 !== 'string' || !/^[\w-]{43}$/.test(secretB64)) {
    throw new Error('Invalid invite or challenge');
  }

  const secret = Uint8Array.from(atob(secretB64.replace(/-/g, '+').replace(/_/g, '/') + '='), c => c.charCodeAt(0));
  if (base64url(secret) !== secretB64) throw new Error('Invalid invite encoding');
  const key = await crypto.subtle.importKey('raw', secret, 'AES-GCM', false, ['encrypt']);
  const deviceId = crypto.randomUUID();
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
  const publicKeyB64 = base64url(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)));
  const additionalData = utf8.encode(`dd-space-pin-v1:${spaceId}:${inviteId}:${nonce}:${deviceId}:${publicKeyB64}`);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const encrypted = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, utf8.encode(pin));
  const proof = base64url([...iv, ...new Uint8Array(encrypted)]);
  const request = {
    type: 'SPACE_JOIN', spaceId, inviteId, deviceId, publicKeyB64,
    displayName: displayName.trim(), isGuest: true, proof,
  };
  sessionKeys.set(request, pair.privateKey);
  return remember === true ? signDevice(request, nonce, "enroll") : request;
}

async function signDevice(request, nonce, membership) {
  const { spaceId, inviteId, deviceId, publicKeyB64 } = request;
  const bytes = utf8.encode(`dd-space-device-v1:${membership}:${spaceId}:${inviteId}:${nonce}:${deviceId}:${publicKeyB64}`);
  const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, sessionSigningKey(request), bytes);
  return Object.assign(request, { membership, signature: base64url(new Uint8Array(signature)) });
}

export async function buildSpaceResume(previousJoin, nonce) {
  const key = sessionSigningKey(previousJoin);
  if (!key || typeof nonce !== 'string' || !/^[\w-]{1,128}$/.test(nonce)) throw new Error('Invalid session');
  const { spaceId, deviceId, publicKeyB64, displayName } = previousJoin;
  const request = { type: 'SPACE_JOIN', spaceId, deviceId, publicKeyB64, displayName, inviteId: 'resume', isGuest: true };
  sessionKeys.set(request, key);
  return signDevice(request, nonce, 'resume');
}

// IndexedDB structured-clones the non-exportable CryptoKey. Never persist the
// invitation fragment, PIN, admission proof or signed challenge.
async function withDevices(mode, operation) {
  const db = await new Promise((resolve, reject) => {
    const open = indexedDB.open('downdone-space-devices', 1);
    open.onupgradeneeded = () => open.result.createObjectStore('devices', { keyPath: 'spaceId' });
    open.onerror = () => reject(open.error);
    open.onsuccess = () => resolve(open.result);
  });
  try {
    return await new Promise((resolve, reject) => {
      const tx = db.transaction('devices', mode);
      const request = operation(tx.objectStore('devices'));
      tx.oncomplete = () => resolve(request.result);
      tx.onabort = () => reject(tx.error);
    });
  } finally {
    db.close();
  }
}

export async function rememberDevice(join) {
  const { spaceId, deviceId, publicKeyB64, displayName } = join;
  const key = sessionSigningKey(join);
  if (join.membership !== 'enroll' || !key || key.extractable) throw new Error('Invalid enrollment');
  await withDevices('readwrite', store => store.put({ spaceId, deviceId, publicKeyB64, displayName, key }));
}

export async function loadDevice(spaceId) {
  const record = await withDevices('readonly', store => store.get(spaceId));
  if (!record || record.spaceId !== spaceId || !record.key || record.key.extractable) return null;
  const { key, ...device } = record;
  sessionKeys.set(device, key);
  return device;
}

export function forgetDevice(spaceId) {
  return withDevices('readwrite', store => store.delete(spaceId));
}

export async function signSpaceAnswer(join, nonce, sdp) {
  const message = utf8.encode(`dd-space-answer-v1:${join.spaceId}:${nonce}:${join.deviceId}:${sdp}`);
  return base64url(new Uint8Array(await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' }, sessionSigningKey(join), message)));
}

const isUint64 = value => typeof value === 'string' && /^(0|[1-9]\d{0,19})$/.test(value) &&
  BigInt(value) <= 18446744073709551615n;

export function canMoveCard(role, item) {
  return role === 'member' && item?.zone_id == null && !item?.deleted &&
    typeof item?.item_id === 'string' && item.item_id.length > 0 &&
    !/[|\x00-\x1f\x7f]/.test(item.item_id) && utf8.encode(item.item_id).length <= 128 &&
    isUint64(item.item_revision) && isUint64(item.access_generation) &&
    Number.isFinite(item.board_x) && Number.isFinite(item.board_y) &&
    Number.isFinite(item.board_width) && item.board_width > 0 &&
    Number.isFinite(item.board_height) && item.board_height > 0 &&
    Number.isSafeInteger(item.board_z_index);
}

export async function canonicalOperationBytes(op) {
  const digest = await crypto.subtle.digest('SHA-256', utf8.encode(op.payload_json));
  const hex = Array.from(new Uint8Array(digest), octet => octet.toString(16).padStart(2, '0')).join('');
  const fields = [op.op_id, op.space_id, op.author_device_id, op.base_item_revision,
    op.action, op.target_item_id ?? '', op.access_generation, op.created_at_ms, hex];
  return utf8.encode('DownDone-Space-Op-v1\0' + fields.join('|'));
}

function validateDragToken(dragToken) {
  if (typeof dragToken !== 'string' || !/^[1-9]\d{0,15}$/.test(dragToken) ||
      !Number.isSafeInteger(Number(dragToken))) {
    throw new Error('Invalid drag_token');
  }
  return dragToken;
}

export async function buildSpaceMove(join, role, item, x, y, dragToken = undefined) {
  if (!canMoveCard(role, item) || !Number.isFinite(x) || !Number.isFinite(y)) {
    throw new Error('Card cannot be moved');
  }
  const hasToken = dragToken !== undefined && dragToken !== null;
  if (hasToken) {
    validateDragToken(dragToken);
    if (Math.abs(x) > 1e7 || Math.abs(y) > 1e7) {
      throw new Error('Invalid drag finish parameters');
    }
  }
  const position = {
    x, y, width: item.board_width, height: item.board_height, z_index: item.board_z_index,
  };
  const fields = {
    op_id: 'op-' + crypto.randomUUID(), space_id: join.spaceId,
    author_device_id: join.deviceId, action: 'move_item', target_item_id: item.item_id,
    created_at_ms: Date.now(), payload_json: JSON.stringify({ board_position: position }),
  };
  const base = item.item_revision;
  const generation = item.access_generation;
  const message = await canonicalOperationBytes({ ...fields, base_item_revision: base, access_generation: generation });
  const signature = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, sessionSigningKey(join), message);
  fields.signature_b64 = base64url(new Uint8Array(signature));
  // Native decoders expect numeric UInt64 fields. Emit only the two validated
  // decimal strings verbatim to avoid rounding through a JS Number.
  const operation = JSON.stringify(fields).slice(0, -1) +
    `,"base_item_revision":${base},"access_generation":${generation}}`;
  const envelope = hasToken ? { type: 'SPACE_MOVE', operation, drag_token: dragToken } : { type: 'SPACE_MOVE', operation };
  const frame = utf8.encode(JSON.stringify(envelope));
  if (frame.length > 4096) throw new Error('Move frame too large');
  return { id: fields.op_id, frame };
}

/**
 * @typedef {{ x: number, y: number }} SpaceCanvasPoint
 * @typedef {{ x: number, y: number, width: number, height: number, z_index: number }} SpaceBoardPosition
 * @typedef {{
 *   zone_id: string,
 *   title: string,
 *   revision: string,
 *   board_x: number,
 *   board_y: number,
 *   board_width: number,
 *   board_height: number,
 *   board_z_index: number,
 * }} SpaceCatalogZoneV2
 * @typedef {{
 *   item_id: string,
 *   item_revision: string,
 *   access_generation: string,
 *   deleted?: boolean,
 *   zone_id?: string | null,
 *   space_id?: string,
 *   board_x?: number,
 *   board_y?: number,
 *   board_width?: number,
 *   board_height?: number,
 *   board_z_index?: number,
 * }} SpaceCatalogItemV2
 * @typedef {{
 *   catalog_version: 2,
 *   space_id: string,
 *   revision: string,
 *   access_generation: string,
 *   zones: SpaceCatalogZoneV2[],
 *   items: SpaceCatalogItemV2[],
 * }} SpaceCatalogV2
 * @typedef {
 *   | { action: 'create_zone', zone_id: string, title: string, board_position: SpaceBoardPosition }
 *   | { action: 'rename_zone', zone_id: string, title: string }
 *   | { action: 'move_zone', zone_id: string, world_origin: SpaceCanvasPoint }
 *   | { action: 'dissolve_zone', zone_id: string }
 *   | { action: 'put_item_in_zone', item_id: string, target_zone_id: string, target_world_origin?: SpaceCanvasPoint | null }
 *   | { action: 'transfer_item_zone', item_id: string, source_zone_id: string, target_zone_id: string, target_world_origin?: SpaceCanvasPoint | null }
 *   | { action: 'extract_item_from_zone', item_id: string, source_zone_id: string, target_world_origin?: SpaceCanvasPoint | null }
 *   | { action: 'move_canvas_item', item_id: string, target_world_origin: SpaceCanvasPoint }
 * } SpaceZoneCommandInput
 */

const rawUint64Tag = Symbol('rawUint64');

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isIdentifier(value) {
  return typeof value === 'string' && value.length > 0 &&
    !/[|\x00-\x1f\x7f]/.test(value) && utf8.encode(value).length <= 128;
}

function isNonBlankIdentifier(value) {
  return isIdentifier(value) && value.trim().length > 0;
}

function validateZoneTitle(value) {
  if (typeof value !== 'string') throw new Error('Invalid zone title');
  const trimmed = value.trim();
  if (!trimmed || utf8.encode(trimmed).length > 256 || /[\x00-\x08\x0a-\x1f]/.test(trimmed)) {
    throw new Error('Invalid zone title');
  }
  return trimmed;
}

function normalizeZero(n) {
  return Object.is(n, -0) ? 0 : n;
}

function copyPoint(value, label) {
  if (!isPlainObject(value) || !Number.isFinite(value.x) || !Number.isFinite(value.y)) {
    throw new Error(`Invalid ${label}`);
  }
  return { x: normalizeZero(value.x), y: normalizeZero(value.y) };
}

function copyBoardPosition(value) {
  if (!isPlainObject(value) ||
      !Number.isFinite(value.x) || !Number.isFinite(value.y) ||
      !Number.isFinite(value.width) || value.width <= 0 ||
      !Number.isFinite(value.height) || value.height <= 0 ||
      !Number.isSafeInteger(value.z_index)) {
    throw new Error('Invalid board_position');
  }
  return {
    x: normalizeZero(value.x),
    y: normalizeZero(value.y),
    width: value.width,
    height: value.height,
    z_index: normalizeZero(value.z_index),
  };
}

function isValidCatalogGeometry(row) {
  return Number.isFinite(row.board_x) && Number.isFinite(row.board_y) &&
    Number.isFinite(row.board_width) && row.board_width > 0 &&
    Number.isFinite(row.board_height) && row.board_height > 0 &&
    Number.isSafeInteger(row.board_z_index);
}

function rawUint64(value) {
  if (!isUint64(value)) throw new Error('Invalid UInt64 value');
  return { [rawUint64Tag]: value };
}

function serializeJsonObject(entries) {
  const parts = [];
  for (const [key, value] of entries) {
    if (value === undefined) continue;
    if (value !== null && typeof value === 'object' && rawUint64Tag in value) {
      const digits = value[rawUint64Tag];
      if (!isUint64(digits)) throw new Error('Invalid UInt64 value');
      parts.push(`${JSON.stringify(key)}:${digits}`);
    } else {
      parts.push(`${JSON.stringify(key)}:${JSON.stringify(value)}`);
    }
  }
  return `{${parts.join(',')}}`;
}

function findUniqueZone(zones, zoneId) {
  if (!isNonBlankIdentifier(zoneId)) throw new Error('Invalid zone_id');
  let found;
  for (const entry of zones) {
    if (entry?.zone_id === zoneId) {
      if (found) throw new Error('Duplicate zone in catalog');
      found = entry;
    }
  }
  if (!found || !isUint64(found.revision) || found.revision === '0' || !isValidCatalogGeometry(found)) {
    throw new Error('Unknown or invalid zone');
  }
  return { zoneId: found.zone_id, revision: found.revision };
}

function findUniqueActiveItem(items, itemId, spaceId, accessGeneration) {
  if (!isIdentifier(itemId)) throw new Error('Invalid item_id');
  let found;
  for (const entry of items) {
    if (entry?.item_id === itemId) {
      if (found) throw new Error('Duplicate item in catalog');
      found = entry;
    }
  }
  if (!found || found.deleted) throw new Error('Item not found or deleted');
  if (found.space_id !== undefined && found.space_id !== spaceId) {
    throw new Error('Item belongs to another space');
  }
  if (!isUint64(found.item_revision) || found.access_generation !== accessGeneration ||
      !isValidCatalogGeometry(found)) {
    throw new Error('Invalid item state in catalog');
  }
  if (found.zone_id != null && !isNonBlankIdentifier(found.zone_id)) {
    throw new Error('Invalid item zone_id in catalog');
  }
  return {
    itemId: found.item_id,
    revision: found.item_revision,
    zoneId: found.zone_id ?? null,
  };
}

/**
 * Build and sign one of the 8 canvas zone commands from a catalog v2 snapshot.
 * All revisions, membership assertions, and coordinates are snapshotted before the first await.
 *
 * @param {object} join Active session request registered with sessionSigningKey.
 * @param {string} role Member role; only 'member' is accepted.
 * @param {SpaceCatalogV2} catalog Authoritative catalog v2 snapshot.
 * @param {SpaceZoneCommandInput} command Discriminated union command by action.
 * @returns {Promise<{ id: string, frame: Uint8Array }>}
 */
export async function buildSpaceZoneCommand(join, role, catalog, command, options = undefined) {
  if (!isPlainObject(join)) throw new Error('Invalid session');
  const signingKey = sessionSigningKey(join);
  if (!signingKey) throw new Error('Missing session signing key');
  const spaceId = join.spaceId;
  const authorDeviceId = join.deviceId;
  if (!isNonBlankIdentifier(spaceId) || !isNonBlankIdentifier(authorDeviceId)) {
    throw new Error('Invalid session identifiers');
  }
  if (role !== 'member') throw new Error('Only members may edit zones');
  if (!isPlainObject(catalog) || catalog.catalog_version !== 2 || catalog.space_id !== spaceId ||
      !isUint64(catalog.access_generation) || !Array.isArray(catalog.zones) || !Array.isArray(catalog.items)) {
    throw new Error('Invalid catalog v2 snapshot');
  }
  const accessGeneration = catalog.access_generation;
  if (!isPlainObject(command) || typeof command.action !== 'string') {
    throw new Error('Invalid zone command');
  }
  const action = command.action;
  const hasDragOptions = options !== undefined;
  let dragToken;
  if (hasDragOptions) {
    if (!isPlainObject(options)) throw new Error('Invalid drag finish options');
    dragToken = validateDragToken(options.dragToken);
    if (action !== 'move_zone' && action !== 'move_canvas_item') {
      throw new Error('drag_token is only allowed for move_zone and move_canvas_item');
    }
  }
  let targetItemId;
  let baseItemRevision;
  let payloadJson;

  switch (action) {
    case 'create_zone': {
      const zoneId = command.zone_id;
      if (!isNonBlankIdentifier(zoneId)) throw new Error('Invalid zone_id');
      if (catalog.zones.some(z => z?.zone_id === zoneId)) throw new Error('Zone already exists');
      const title = validateZoneTitle(command.title);
      const boardPosition = copyBoardPosition(command.board_position);
      targetItemId = undefined;
      baseItemRevision = '0';
      payloadJson = serializeJsonObject([
        ['zone_id', zoneId],
        ['title', title],
        ['board_position', boardPosition],
      ]);
      break;
    }
    case 'rename_zone': {
      const zone = findUniqueZone(catalog.zones, command.zone_id);
      const title = validateZoneTitle(command.title);
      targetItemId = undefined;
      baseItemRevision = zone.revision;
      payloadJson = serializeJsonObject([
        ['zone_id', zone.zoneId],
        ['base_zone_revision', rawUint64(zone.revision)],
        ['title', title],
      ]);
      break;
    }
    case 'move_zone': {
      const zone = findUniqueZone(catalog.zones, command.zone_id);
      const worldOrigin = copyPoint(command.world_origin, 'world_origin');
      if (hasDragOptions) {
        if (Math.abs(worldOrigin.x) > 1e7 || Math.abs(worldOrigin.y) > 1e7) {
          throw new Error('Drag coordinates out of range');
        }
        if (options.expectedZoneRevision !== undefined && options.expectedZoneRevision !== zone.revision) {
          throw new Error('Zone revision changed');
        }
      }
      targetItemId = undefined;
      baseItemRevision = zone.revision;
      payloadJson = serializeJsonObject([
        ['zone_id', zone.zoneId],
        ['base_zone_revision', rawUint64(zone.revision)],
        ['world_origin', worldOrigin],
      ]);
      break;
    }
    case 'dissolve_zone': {
      const zone = findUniqueZone(catalog.zones, command.zone_id);
      targetItemId = undefined;
      baseItemRevision = zone.revision;
      payloadJson = serializeJsonObject([
        ['zone_id', zone.zoneId],
        ['base_zone_revision', rawUint64(zone.revision)],
      ]);
      break;
    }
    case 'put_item_in_zone': {
      const item = findUniqueActiveItem(catalog.items, command.item_id, spaceId, accessGeneration);
      if (item.zoneId !== null) throw new Error('Item is already in a zone');
      const targetZone = findUniqueZone(catalog.zones, command.target_zone_id);
      const targetWorldOrigin = command.target_world_origin == null
        ? undefined
        : copyPoint(command.target_world_origin, 'target_world_origin');
      targetItemId = item.itemId;
      baseItemRevision = item.revision;
      payloadJson = serializeJsonObject([
        ['target_zone_id', targetZone.zoneId],
        ['base_target_zone_revision', rawUint64(targetZone.revision)],
        ['target_world_origin', targetWorldOrigin],
      ]);
      break;
    }
    case 'transfer_item_zone': {
      const item = findUniqueActiveItem(catalog.items, command.item_id, spaceId, accessGeneration);
      const sourceZoneId = command.source_zone_id;
      const targetZoneId = command.target_zone_id;
      if (!isNonBlankIdentifier(sourceZoneId) || !isNonBlankIdentifier(targetZoneId)) {
        throw new Error('Invalid zone_id');
      }
      if (sourceZoneId === targetZoneId) throw new Error('Cannot transfer item within the same zone');
      if (item.zoneId === null || item.zoneId !== sourceZoneId) {
        throw new Error('Item source zone mismatch');
      }
      const sourceZone = findUniqueZone(catalog.zones, sourceZoneId);
      const targetZone = findUniqueZone(catalog.zones, targetZoneId);
      const targetWorldOrigin = command.target_world_origin == null
        ? undefined
        : copyPoint(command.target_world_origin, 'target_world_origin');
      targetItemId = item.itemId;
      baseItemRevision = item.revision;
      payloadJson = serializeJsonObject([
        ['source_zone_id', sourceZone.zoneId],
        ['base_source_zone_revision', rawUint64(sourceZone.revision)],
        ['target_zone_id', targetZone.zoneId],
        ['base_target_zone_revision', rawUint64(targetZone.revision)],
        ['target_world_origin', targetWorldOrigin],
      ]);
      break;
    }
    case 'extract_item_from_zone': {
      const item = findUniqueActiveItem(catalog.items, command.item_id, spaceId, accessGeneration);
      const sourceZoneId = command.source_zone_id;
      if (!isNonBlankIdentifier(sourceZoneId)) throw new Error('Invalid zone_id');
      if (item.zoneId === null || item.zoneId !== sourceZoneId) {
        throw new Error('Item source zone mismatch');
      }
      const sourceZone = findUniqueZone(catalog.zones, sourceZoneId);
      const targetWorldOrigin = command.target_world_origin == null
        ? undefined
        : copyPoint(command.target_world_origin, 'target_world_origin');
      targetItemId = item.itemId;
      baseItemRevision = item.revision;
      payloadJson = serializeJsonObject([
        ['source_zone_id', sourceZone.zoneId],
        ['base_source_zone_revision', rawUint64(sourceZone.revision)],
        ['target_world_origin', targetWorldOrigin],
      ]);
      break;
    }
    case 'move_canvas_item': {
      const item = findUniqueActiveItem(catalog.items, command.item_id, spaceId, accessGeneration);
      const targetWorldOrigin = copyPoint(command.target_world_origin, 'target_world_origin');
      let expectedZoneId;
      let baseZoneRevision;
      let resolvedZoneRev;
      if (item.zoneId !== null) {
        const zone = findUniqueZone(catalog.zones, item.zoneId);
        expectedZoneId = zone.zoneId;
        resolvedZoneRev = zone.revision;
        baseZoneRevision = rawUint64(zone.revision);
      }
      if (hasDragOptions) {
        if (Math.abs(targetWorldOrigin.x) > 1e7 || Math.abs(targetWorldOrigin.y) > 1e7) {
          throw new Error('Drag coordinates out of range');
        }
        if (options.expectedItemRevision !== undefined && options.expectedItemRevision !== item.revision) {
          throw new Error('Item revision changed');
        }
        if ('expectedZoneId' in options && (options.expectedZoneId ?? null) !== item.zoneId) {
          throw new Error('Item parent zone changed');
        }
        if (options.expectedZoneRevision !== undefined && options.expectedZoneRevision !== resolvedZoneRev) {
          throw new Error('Zone revision changed');
        }
      }
      targetItemId = item.itemId;
      baseItemRevision = item.revision;
      payloadJson = serializeJsonObject([
        ['expected_zone_id', expectedZoneId],
        ['base_zone_revision', baseZoneRevision],
        ['target_world_origin', targetWorldOrigin],
      ]);
      break;
    }
    default:
      throw new Error('Unsupported zone command action');
  }

  const opId = 'op-' + crypto.randomUUID();
  const createdAtMs = Date.now();
  const message = await canonicalOperationBytes({
    op_id: opId,
    space_id: spaceId,
    author_device_id: authorDeviceId,
    base_item_revision: baseItemRevision,
    action,
    target_item_id: targetItemId,
    access_generation: accessGeneration,
    created_at_ms: createdAtMs,
    payload_json: payloadJson,
  });
  const signature = await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' }, signingKey, message,
  );
  const signatureB64 = base64url(new Uint8Array(signature));
  const operation = serializeJsonObject([
    ['op_id', opId],
    ['space_id', spaceId],
    ['author_device_id', authorDeviceId],
    ['action', action],
    ['target_item_id', targetItemId],
    ['created_at_ms', createdAtMs],
    ['payload_json', payloadJson],
    ['signature_b64', signatureB64],
    ['base_item_revision', rawUint64(baseItemRevision)],
    ['access_generation', rawUint64(accessGeneration)],
  ]);
  const envelope = hasDragOptions
    ? { type: 'SPACE_ZONE_COMMAND', operation, drag_token: dragToken }
    : { type: 'SPACE_ZONE_COMMAND', operation };
  const frame = utf8.encode(JSON.stringify(envelope));
  if (frame.length > 4096) throw new Error('Zone command frame too large');
  return { id: opId, frame };
}

/**
 * @typedef {{
 *   id: string,
 *   frame: Uint8Array,
 *   spaceId: string,
 *   deviceId: string,
 *   publicKeyB64: string,
 *   accessGeneration: string,
 * }} PreparedSpaceZoneCommand
 * @typedef {{
 *   id: string,
 *   status: 'applied' | 'duplicate' | 'conflict' | 'denied' | 'timeout' | 'unknown',
 *   revision?: string,
 *   prepared: PreparedSpaceZoneCommand,
 *   synced: boolean,
 * }} SpaceZoneCommandOutcome
 */

const ZONE_RESULT_STATUSES = new Set(['applied', 'duplicate', 'conflict', 'denied']);

function parseZoneResult(msg, byteLength) {
  if (!isPlainObject(msg) || msg.type !== 'SPACE_ZONE_RESULT') return null;
  if (typeof byteLength !== 'number' || !Number.isFinite(byteLength) || byteLength > 512) return null;
  if (!isNonBlankIdentifier(msg.id) || typeof msg.status !== 'string' || !ZONE_RESULT_STATUSES.has(msg.status)) {
    return null;
  }
  if (msg.status === 'denied') {
    if ('revision' in msg) return null;
    return { id: msg.id, status: 'denied' };
  }
  if (!isUint64(msg.revision)) return null;
  return { id: msg.id, status: msg.status, revision: msg.revision };
}

function resolveZoneFrameLimit(getMaxMessageSize) {
  const raw = typeof getMaxMessageSize === 'function' ? getMaxMessageSize() : undefined;
  const sctp = typeof raw === 'number' && Number.isFinite(raw) && raw > 0 ? Math.floor(raw) : 65536;
  return Math.min(4096, sctp);
}

/**
 * Coordinate single-flight sending, ACK correlation, catalog synchronization,
 * and explicit idempotent retry for guest canvas zone commands.
 */
export function createSpaceZoneSender({
  getSession,
  getRole,
  getChannel,
  getMaxMessageSize,
  reader,
  canSendZoneDrag,
  timeoutMs = 10000,
  syncFallbackMs = 50,
}) {
  let epoch = 0;
  let signing = false;
  let pending = null;
  let latestRevision = -1n;

  function clearTimers(entry) {
    if (!entry) return;
    if (entry.ackTimer !== undefined) clearTimeout(entry.ackTimer);
    if (entry.syncTimer !== undefined) clearTimeout(entry.syncTimer);
    entry.ackTimer = entry.syncTimer = undefined;
  }

  function settle(entry, outcome) {
    if (pending !== entry) return;
    clearTimers(entry);
    pending = null;
    entry.resolve(outcome);
  }

  function requestRefreshSafe() {
    try { reader?.refresh(); } catch {}
  }

  function sessionSnapshot() {
    const join = getSession?.();
    if (!isPlainObject(join)) return null;
    if (!isNonBlankIdentifier(join.spaceId) || !isNonBlankIdentifier(join.deviceId) ||
        typeof join.publicKeyB64 !== 'string' || !join.publicKeyB64) {
      return null;
    }
    return { join, spaceId: join.spaceId, deviceId: join.deviceId, publicKeyB64: join.publicKeyB64 };
  }

  function matchesIdentity(prepared, session, catalog) {
    return prepared.spaceId === session.spaceId &&
      prepared.deviceId === session.deviceId &&
      prepared.publicKeyB64 === session.publicKeyB64 &&
      prepared.accessGeneration === catalog.access_generation;
  }

  function canSend() {
    const session = sessionSnapshot();
    const dc = getChannel?.();
    return !!session && getRole?.() === 'member' && dc?.readyState === 'open' &&
      !signing && !pending && reader?.canSendZoneCommands?.() === true;
  }

  function dispatchPrepared(prepared, channel, startEpoch) {
    const limit = resolveZoneFrameLimit(getMaxMessageSize);
    if (prepared.frame.byteLength === 0 || prepared.frame.byteLength > limit) {
      throw new Error('Zone command frame exceeds channel limit');
    }
    if (epoch !== startEpoch || getChannel?.() !== channel || channel.readyState !== 'open') {
      throw new Error('Channel changed before send');
    }
    return new Promise((resolve, reject) => {
      const entry = {
        id: prepared.id,
        channel,
        prepared,
        ack: null,
        targetRevision: -1n,
        ackTimer: undefined,
        syncTimer: undefined,
        resolve,
      };
      pending = entry;
      try {
        channel.send(prepared.frame);
      } catch (err) {
        if (pending === entry) pending = null;
        reject(err);
        return;
      }
      entry.ackTimer = setTimeout(() => {
        if (pending !== entry) return;
        requestRefreshSafe();
        if (entry.ack) {
          settle(entry, {
            id: entry.id,
            status: entry.ack.status,
            revision: entry.ack.revision,
            prepared: entry.prepared,
            synced: latestRevision >= entry.targetRevision,
          });
        } else {
          settle(entry, {
            id: entry.id,
            status: 'timeout',
            prepared: entry.prepared,
            synced: false,
          });
        }
      }, timeoutMs);
    });
  }

  async function send(command) {
    const session = sessionSnapshot();
    const dc = getChannel?.();
    const catalog = reader?.currentCatalog?.();
    if (!session || getRole?.() !== 'member' || dc?.readyState !== 'open' ||
        signing || pending || reader?.canSendZoneCommands?.() !== true || !catalog) {
      throw new Error('Zone commands are unavailable');
    }
    const startEpoch = epoch;
    const accessGeneration = catalog.access_generation;
    signing = true;
    let built;
    try {
      built = await buildSpaceZoneCommand(session.join, 'member', catalog, command);
    } finally {
      signing = false;
    }
    const currentSession = sessionSnapshot();
    const currentCatalog = reader?.currentCatalog?.();
    if (epoch !== startEpoch || !currentSession || getRole?.() !== 'member' ||
        getChannel?.() !== dc || dc.readyState !== 'open' || pending ||
        reader?.canSendZoneCommands?.() !== true || !currentCatalog ||
        currentSession.spaceId !== session.spaceId ||
        currentSession.deviceId !== session.deviceId ||
        currentSession.publicKeyB64 !== session.publicKeyB64 ||
        currentCatalog.access_generation !== accessGeneration) {
      throw new Error('Session or catalog changed during signing');
    }
    /** @type {PreparedSpaceZoneCommand} */
    const prepared = {
      id: built.id,
      frame: new Uint8Array(built.frame),
      spaceId: session.spaceId,
      deviceId: session.deviceId,
      publicKeyB64: session.publicKeyB64,
      accessGeneration,
    };
    return dispatchPrepared(prepared, dc, startEpoch);
  }

  async function retry(prepared) {
    if (!isPlainObject(prepared) || !isNonBlankIdentifier(prepared.id) ||
        !(prepared.frame instanceof Uint8Array) ||
        !isNonBlankIdentifier(prepared.spaceId) || !isNonBlankIdentifier(prepared.deviceId) ||
        typeof prepared.publicKeyB64 !== 'string' || !prepared.publicKeyB64 ||
        !isUint64(prepared.accessGeneration)) {
      throw new Error('Invalid prepared zone command');
    }
    const session = sessionSnapshot();
    const dc = getChannel?.();
    const catalog = reader?.currentCatalog?.();
    if (!session || getRole?.() !== 'member' || dc?.readyState !== 'open' ||
        signing || pending || reader?.canSendZoneCommands?.() !== true || !catalog) {
      throw new Error('Zone commands are unavailable');
    }
    if (!matchesIdentity(prepared, session, catalog)) {
      throw new Error('Prepared zone command does not match the active session');
    }
    /** @type {PreparedSpaceZoneCommand} */
    const snapshot = {
      id: prepared.id,
      frame: new Uint8Array(prepared.frame),
      spaceId: prepared.spaceId,
      deviceId: prepared.deviceId,
      publicKeyB64: prepared.publicKeyB64,
      accessGeneration: prepared.accessGeneration,
    };
    return dispatchPrepared(snapshot, dc, epoch);
  }

  function handleResult(msg, sourceChannel, byteLength) {
    const parsed = parseZoneResult(msg, byteLength);
    if (!parsed) return false;
    const entry = pending;
    if (!entry || entry.ack || sourceChannel !== entry.channel || parsed.id !== entry.id) {
      return false;
    }
    if (parsed.status === 'denied') {
      settle(entry, {
        id: entry.id,
        status: 'denied',
        prepared: entry.prepared,
        synced: true,
      });
      return true;
    }
    const targetRev = BigInt(parsed.revision);
    if (parsed.status === 'conflict') {
      const synced = latestRevision >= targetRev;
      if (!synced) requestRefreshSafe();
      settle(entry, {
        id: entry.id,
        status: 'conflict',
        revision: parsed.revision,
        prepared: entry.prepared,
        synced,
      });
      return true;
    }
    if (latestRevision >= targetRev) {
      settle(entry, {
        id: entry.id,
        status: parsed.status,
        revision: parsed.revision,
        prepared: entry.prepared,
        synced: true,
      });
      return true;
    }
    entry.ack = parsed;
    entry.targetRevision = targetRev;
    if (parsed.status === 'duplicate') {
      requestRefreshSafe();
    } else {
      entry.syncTimer = setTimeout(() => {
        if (pending === entry && entry.ack && latestRevision < entry.targetRevision) {
          requestRefreshSafe();
        }
      }, syncFallbackMs);
    }
    return true;
  }

  function onCatalogPublished(catalog) {
    if (isPlainObject(catalog) && isUint64(catalog.revision)) {
      const rev = BigInt(catalog.revision);
      if (rev > latestRevision) latestRevision = rev;
    }
    const entry = pending;
    if (entry?.ack && latestRevision >= entry.targetRevision) {
      settle(entry, {
        id: entry.id,
        status: entry.ack.status,
        revision: entry.ack.revision,
        prepared: entry.prepared,
        synced: true,
      });
    }
  }

  function supportsZoneDragCatalog(catalog) {
    return !!catalog &&
      catalog.catalog_version === 2 &&
      catalog.zone_commands_version === 1 &&
      catalog.cursor_version === 1 &&
      catalog.drag_version === 1 &&
      catalog.zone_drag_version === 1 &&
      (typeof canSendZoneDrag === 'function' ? canSendZoneDrag() === true : true);
  }

  function snapshotDragTargetVersions(catalog, spaceId, command) {
    if (command.action === 'move_zone') {
      const zone = findUniqueZone(catalog.zones, command.zone_id);
      return { kind: 'zone', zoneId: zone.zoneId, zoneRevision: zone.revision };
    }
    const item = findUniqueActiveItem(catalog.items, command.item_id, spaceId, catalog.access_generation);
    let zoneRevision;
    if (item.zoneId !== null) {
      zoneRevision = findUniqueZone(catalog.zones, item.zoneId).revision;
    }
    return { kind: 'card', itemId: item.itemId, itemRevision: item.revision, zoneId: item.zoneId, zoneRevision };
  }

  function sameDragTargetVersions(a, b) {
    if (a.kind !== b.kind) return false;
    if (a.kind === 'zone') return a.zoneId === b.zoneId && a.zoneRevision === b.zoneRevision;
    return a.itemId === b.itemId && a.itemRevision === b.itemRevision &&
      a.zoneId === b.zoneId && a.zoneRevision === b.zoneRevision;
  }

  function canFinishZoneDrag() {
    if (!canSend()) return false;
    return supportsZoneDragCatalog(reader?.currentCatalog?.());
  }

  async function finishDrag(command, dragToken, expected = undefined) {
    const validToken = validateDragToken(dragToken);
    if (!isPlainObject(command) || (command.action !== 'move_zone' && command.action !== 'move_canvas_item')) {
      throw new Error('drag_token is only allowed for move_zone and move_canvas_item');
    }
    const session = sessionSnapshot();
    const dc = getChannel?.();
    const catalog = reader?.currentCatalog?.();
    if (!session || getRole?.() !== 'member' || dc?.readyState !== 'open' ||
        signing || pending || reader?.canSendZoneCommands?.() !== true || !supportsZoneDragCatalog(catalog)) {
      throw new Error('Zone drag commands are unavailable');
    }
    const beforeVersions = snapshotDragTargetVersions(catalog, session.spaceId, command);
    const dragOptions = isPlainObject(expected) ? { ...expected, dragToken: validToken } : { dragToken: validToken };
    const startEpoch = epoch;
    const accessGeneration = catalog.access_generation;
    signing = true;
    let built;
    try {
      built = await buildSpaceZoneCommand(session.join, 'member', catalog, command, dragOptions);
    } finally {
      signing = false;
    }
    const currentSession = sessionSnapshot();
    const currentCatalog = reader?.currentCatalog?.();
    if (epoch !== startEpoch || !currentSession || getRole?.() !== 'member' ||
        getChannel?.() !== dc || dc.readyState !== 'open' || pending ||
        reader?.canSendZoneCommands?.() !== true || !supportsZoneDragCatalog(currentCatalog) ||
        currentSession.spaceId !== session.spaceId ||
        currentSession.deviceId !== session.deviceId ||
        currentSession.publicKeyB64 !== session.publicKeyB64 ||
        currentCatalog.access_generation !== accessGeneration) {
      throw new Error('Session or catalog changed during signing');
    }
    const afterVersions = snapshotDragTargetVersions(currentCatalog, currentSession.spaceId, command);
    if (!sameDragTargetVersions(beforeVersions, afterVersions)) {
      throw new Error('Target version changed during signing');
    }
    /** @type {PreparedSpaceZoneCommand} */
    const prepared = {
      id: built.id,
      frame: new Uint8Array(built.frame),
      spaceId: session.spaceId,
      deviceId: session.deviceId,
      publicKeyB64: session.publicKeyB64,
      accessGeneration,
    };
    return dispatchPrepared(prepared, dc, startEpoch);
  }

  function reset() {
    epoch += 1;
    latestRevision = -1n;
    const entry = pending;
    if (entry) {
      if (entry.ack) {
        settle(entry, {
          id: entry.id,
          status: entry.ack.status,
          revision: entry.ack.revision,
          prepared: entry.prepared,
          synced: false,
        });
      } else {
        settle(entry, {
          id: entry.id,
          status: 'unknown',
          prepared: entry.prepared,
          synced: false,
        });
      }
    }
  }

  return { canSend, canFinishZoneDrag, isBusy: () => signing || !!pending, send, finishDrag, retry, handleResult, onCatalogPublished, reset };
}
