import {
  DEFAULT_SIGNALING_ORIGIN, base64UrlDecode, base64UrlEncode, bytesToHex, concatBytes,
  randomBytes, utf8Encode, validateStunOnlyIceServers, zeroize,
} from './crypto.ts';
import type { StunIceServer } from './crypto.ts';

export type SpaceGuestEvent =
  | { type: 'checking' | 'waitingForApproval' }
  | { type: 'admitted'; role: 'member' | 'viewer'; deviceId: string; organizerId: string;
      organizerPublicKey: string; iceServers: StunIceServer[]; signingKey: CryptoKey }
  | { type: 'offer'; sdp: string }
  | { type: 'ice'; candidate: RTCIceCandidateInit }
  | { type: 'ended'; code: string };

type Card = Record<string, unknown> & { item_id: string };

function uint64(value: unknown): value is string {
  return typeof value === 'string' && /^(0|[1-9]\d{0,19})$/.test(value) && BigInt(value) <= 18446744073709551615n;
}

export function canMoveCard(role: string, item: Card) {
  return role === 'member' && item?.zone_id == null && !item?.deleted &&
    typeof item?.item_id === 'string' && item.item_id.length > 0 &&
    !/[|\x00-\x1f\x7f]/.test(item.item_id) && utf8Encode(item.item_id).length <= 128 &&
    uint64(item.item_revision) && uint64(item.access_generation) &&
    Number.isFinite(item.board_x) && Number.isFinite(item.board_y) &&
    typeof item.board_width === 'number' && Number.isFinite(item.board_width) && item.board_width > 0 &&
    typeof item.board_height === 'number' && Number.isFinite(item.board_height) && item.board_height > 0 &&
    Number.isSafeInteger(item.board_z_index);
}

function parseInvitation(link: string) {
  const url = new URL(link);
  const spaceId = /^\/space\/([\w-]{8,128})$/.exec(url.pathname)?.[1];
  const inviteId = /^\?i=([\w-]{4,128})$/.exec(url.search)?.[1];
  if (![DEFAULT_SIGNALING_ORIGIN, 'https://downdone.denbych.com'].includes(url.origin)
      || url.username || url.password || !spaceId || !inviteId || !/^#[\w-]{43}$/.test(url.hash)) {
    throw new Error('Invalid space invitation');
  }
  const secret = base64UrlDecode(url.hash.slice(1));
  if (secret.length !== 32 || base64UrlEncode(secret) !== url.hash.slice(1)) throw new Error('Invalid invite key');
  return { url: 'wss://' + url.host + '/ws/v1/spaces', spaceId, inviteId, secret };
}

/** One temporary device per connection. Only the organizer can negotiate the control channel. */
export function joinSpaceGuest(
  link: string, name: string, pin: string, notify: (event: SpaceGuestEvent) => void,
  openSocket: (url: string) => WebSocket = url => new WebSocket(url),
) {
  const displayName = name.trim();
  if (!/^\d{4}$/.test(pin) || !displayName || displayName.length > 80) throw new Error('Invalid join details');
  const { url, spaceId, inviteId, secret } = parseInvitation(link);
  const deviceId = crypto.randomUUID();
  const ws = openSocket(url);
  let organizerId = '';
  let role: 'member' | 'viewer' = 'viewer';
  let challenge = '';
  let signingKey: CryptoKey | undefined;
  let iceServers: StunIceServer[] | undefined;
  let ended = false;
  let timer = setTimeout(() => end('TIMEOUT'), 30000);

  function end(code: string) {
    if (ended) return;
    ended = true;
    clearTimeout(timer);
    zeroize(secret);
    pin = '';
    signingKey = undefined;
    ws.close();
    notify({ type: 'ended', code });
  }

  async function authenticate(nonce: string) {
    const key = await crypto.subtle.importKey('raw', secret, 'AES-GCM', false, ['encrypt']);
    zeroize(secret);
    const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
    const publicKeyB64 = base64UrlEncode(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)));
    const iv = randomBytes(12);
    const additionalData = utf8Encode(`dd-space-pin-v1:${spaceId}:${inviteId}:${nonce}:${deviceId}:${publicKeyB64}`);
    const clear = utf8Encode(pin);
    pin = '';
    const encrypted = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, clear)
      .finally(() => zeroize(clear));
    if (ended) return;
    signingKey = pair.privateKey;
    ws.send(JSON.stringify({ type: 'SPACE_JOIN', spaceId, inviteId, deviceId, displayName, isGuest: true,
      publicKeyB64, proof: base64UrlEncode(concatBytes(iv, new Uint8Array(encrypted))) }));
  }

  ws.onclose = () => end('DISCONNECTED');
  ws.onerror = () => end('CONNECTION_FAILED');
  ws.onmessage = ({ data }) => {
    try {
      if (typeof data !== 'string' || data.length > 131072) return end('INVALID_MESSAGE');
      const msg = JSON.parse(data);
      if (msg.spaceId !== undefined && msg.spaceId !== spaceId) return end('CROSS_SPACE');
      switch (msg.type) {
        case 'CHALLENGE':
          if (challenge || typeof msg.nonce !== 'string' || !/^[a-f0-9]{64}$/.test(msg.nonce)) return end('INVALID_CHALLENGE');
          challenge = msg.nonce;
          void authenticate(challenge).catch(() => end('AUTH_FAILED'));
          break;
        case 'SPACE_JOIN_PENDING':
          if (!signingKey || iceServers || msg.peerId !== deviceId) return end('INVALID_PENDING');
          iceServers = Array.isArray(msg.iceServers) && msg.iceServers.length === 0
            ? [] : validateStunOnlyIceServers(msg.iceServers);
          notify({ type: 'checking' });
          break;
        case 'SPACE_APPROVAL_PENDING':
          if (!iceServers || organizerId || msg.peerId !== deviceId || msg.requestId !== challenge) return end('INVALID_APPROVAL');
          clearTimeout(timer);
          timer = setTimeout(() => end('TIMEOUT'), 300000);
          notify({ type: 'waitingForApproval' });
          break;
        case 'SPACE_ADMITTED':
          if (!signingKey || !iceServers || organizerId || msg.peerId !== deviceId || !msg.organizerDeviceId
              || typeof msg.organizerDeviceId !== 'string' || typeof msg.organizerPublicKeyB64 !== 'string'
              || !['member', 'viewer'].includes(msg.role)) return end('INVALID_ADMISSION');
          organizerId = msg.organizerDeviceId;
          role = msg.role;
          clearTimeout(timer);
          notify({ type: 'admitted', role: msg.role, deviceId, organizerId, signingKey, iceServers,
            organizerPublicKey: msg.organizerPublicKeyB64 });
          break;
        case 'SPACE_OFFER':
          if (organizerId && msg.fromPeerId === organizerId && typeof msg.sdp === 'string') notify({ type: 'offer', sdp: msg.sdp });
          break;
        case 'SPACE_ICE_CANDIDATE':
          if (organizerId && msg.fromPeerId === organizerId && typeof msg.candidate === 'string') {
            notify({ type: 'ice', candidate: { candidate: msg.candidate, sdpMid: msg.sdpMid, sdpMLineIndex: msg.sdpMLineIndex } });
          }
          break;
        case 'SPACE_ORGANIZER_STATUS':
          if (!msg.online) end('ORGANIZER_OFFLINE');
          break;
        case 'SPACE_PEER_REVOKED':
          if (msg.peerId === deviceId) end('SPACE_ACCESS_DENIED');
          break;
        case 'SPACE_ACCESS_DENIED': case 'SPACE_PAUSED': case 'SPACE_SAVED': case 'SPACE_EXPIRED': case 'SPACE_CLOSED':
          end(msg.type);
          break;
        case 'ERROR':
          end(typeof msg.code === 'string' && /^[A-Z_]{1,64}$/.test(msg.code) ? msg.code : 'ERROR');
      }
    } catch { end('INVALID_MESSAGE'); }
  };

  function relay(payload: Record<string, unknown>) {
    if (!organizerId || ended) throw new Error('Not admitted');
    ws.send(JSON.stringify({ ...payload, spaceId, toPeerId: organizerId }));
  }

  return {
    spaceId,
    close: () => end('CANCELLED'),
    async signMove(item: Card, x: number, y: number) {
      if (ended || !organizerId || !signingKey || !canMoveCard(role, item) ||
          !Number.isFinite(x) || !Number.isFinite(y)) throw new Error('Card cannot be moved');
      const base = item.item_revision;
      const generation = item.access_generation;
      const position = { x, y, width: item.board_width, height: item.board_height, z_index: item.board_z_index };
      const fields = {
        op_id: 'op-' + crypto.randomUUID(), space_id: spaceId, author_device_id: deviceId,
        action: 'move_item', target_item_id: item.item_id, created_at_ms: Date.now(),
        payload_json: JSON.stringify({ board_position: position }),
      };
      const digest = await crypto.subtle.digest('SHA-256', utf8Encode(fields.payload_json));
      const canonical = [fields.op_id, spaceId, deviceId, base, fields.action, fields.target_item_id,
        generation, fields.created_at_ms, bytesToHex(new Uint8Array(digest))].join('|');
      const signed = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, signingKey,
        utf8Encode('DownDone-Space-Op-v1\0' + canonical));
      if (ended) throw new Error('Guest disconnected');
      const signature_b64 = base64UrlEncode(new Uint8Array(signed));
      // Preserve the exact decimal bytes for native UInt64 fields, even above Number.MAX_SAFE_INTEGER.
      const operation = JSON.stringify({ ...fields, signature_b64 }).slice(0, -1) +
        `,"base_item_revision":${base},"access_generation":${generation}}`;
      const frame = utf8Encode(JSON.stringify({ type: 'SPACE_MOVE', operation }));
      if (frame.byteLength > 4096) throw new Error('Move frame too large');
      return { id: fields.op_id, frame };
    },
    answer: (sdp: string) => {
      if (!organizerId || !signingKey || ended) throw new Error('Not admitted');
      const message = utf8Encode(`dd-space-answer-v1:${spaceId}:${challenge}:${deviceId}:${sdp}`);
      return crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, signingKey, message)
        .then(raw => relay({ type: 'SPACE_ANSWER', sdp, signature: base64UrlEncode(new Uint8Array(raw)) }));
    },
    sendIce: ({ candidate, sdpMid, sdpMLineIndex }: RTCIceCandidateInit) =>
      relay({ type: 'SPACE_ICE_CANDIDATE', candidate, sdpMid, sdpMLineIndex }),
  };
}
