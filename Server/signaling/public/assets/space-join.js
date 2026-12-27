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

export async function buildSpaceMove(join, role, item, x, y) {
  if (!canMoveCard(role, item) || !Number.isFinite(x) || !Number.isFinite(y)) {
    throw new Error('Card cannot be moved');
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
  const frame = utf8.encode(JSON.stringify({ type: 'SPACE_MOVE', operation }));
  if (frame.length > 4096) throw new Error('Move frame too large');
  return { id: fields.op_id, frame };
}
