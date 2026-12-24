// Each browser join creates a new session identity. Retain its non-exportable
// signing key only while the caller owns the request, never on the wire.
const sessionKeys = new WeakMap();
const utf8 = new TextEncoder();

function base64url(bytes) {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export function sessionSigningKey(request) {
  return sessionKeys.get(request);
}

export async function buildSpaceJoin({ spaceId, inviteId, secretB64, nonce, displayName, pin }) {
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
  return request;
}
