import {
  DEFAULT_SIGNALING_ORIGIN, base64UrlDecode, base64UrlEncode, bytesToHex, concatBytes,
  randomBytes, utf8Encode, validateStunOnlyIceServers, zeroize,
} from './crypto.ts';
import type { StunIceServer } from './crypto.ts';

export type SpaceGuestTarget = string | { type: 'resume'; origin: string; spaceId: string };
export type SpaceGuestIdentityMode = 'auto' | 'temporary' | 'enroll' | 'resume';

export interface SpaceGuestBeginSessionResult {
  route: 'temporary_guest' | 'trusted_enroll' | 'trusted_resume';
  guestSessionId?: string;
  deviceId?: string;
  publicKeyB64?: string;
  organizerDeviceId?: string;
  organizerPublicKeyB64?: string;
}

export interface SpaceGuestNativeAuthAdapter {
  beginSession(params: {
    spaceId: string;
    origin: string;
    mode: 'auto' | 'enroll' | 'resume';
    inviteId?: string;
    expectedOrganizerDeviceId?: string;
    expectedOrganizerPublicKeyB64?: string;
  }): Promise<SpaceGuestBeginSessionResult>;
  signJoin(params: {
    guestSessionId: string;
    spaceId: string;
    inviteId: string;
    nonce: string;
  }): Promise<{ signature: string }>;
  confirmAdmission(params: {
    guestSessionId: string;
    spaceId: string;
    role: 'member' | 'viewer';
    organizerDeviceId: string;
    organizerPublicKeyB64: string;
  }): Promise<void>;
  signAnswer(params: {
    guestSessionId: string;
    spaceId: string;
    sdp: string;
  }): Promise<{ signature: string }>;
  signMove(params: {
    guestSessionId: string;
    spaceId: string;
    itemId: string;
    baseItemRevision: string;
    accessGeneration: string;
    x: number;
    y: number;
    width: number;
    height: number;
    zIndex: number;
    dragToken?: string;
  }): Promise<{ id: string; frameJson: string }>;
  signZoneCommand(params: {
    guestSessionId: string;
    spaceId: string;
    accessGeneration: string;
    action: SpaceZoneCommandInput['action'];
    targetItemId?: string;
    baseItemRevision: string;
    zoneId?: string;
    title?: string;
    boardPosition?: SpaceBoardPosition;
    baseZoneRevision?: string;
    worldOrigin?: SpaceCanvasPoint;
    sourceZoneId?: string;
    baseSourceZoneRevision?: string;
    targetZoneId?: string;
    baseTargetZoneRevision?: string;
    targetWorldOrigin?: SpaceCanvasPoint;
    expectedZoneId?: string;
    dragToken?: string;
  }): Promise<{
    id: string;
    frameJson: string;
    spaceId: string;
    deviceId: string;
    publicKeyB64: string;
    accessGeneration: string;
  }>;
  bindFileStatusSession?(params: {
    guestSessionId: string;
    spaceId: string;
    accessGeneration: string;
    checkSessionId: string;
  }): Promise<{ epoch: number }>;
  endSession(params: {
    guestSessionId: string;
    reason?: string;
  }): Promise<void>;
}

export interface SpaceGuestJoinOptions {
  nativeAuth?: SpaceGuestNativeAuthAdapter;
  identityMode?: SpaceGuestIdentityMode;
  expectedOrganizer?: { deviceId: string; publicKeyB64: string };
}

export type SpaceGuestEvent =
  | { type: 'checking' | 'waitingForApproval' }
  | { type: 'admitted'; role: 'member' | 'viewer'; deviceId: string; publicKeyB64: string; organizerId: string;
      organizerPublicKey: string; iceServers: StunIceServer[]; signingKey?: CryptoKey;
      trustedSession?: { guestSessionId: string; route: 'trusted_enroll' | 'trusted_resume' } }
  | { type: 'offer'; sdp: string }
  | { type: 'ice'; candidate: RTCIceCandidateInit }
  | { type: 'ended'; code: string };

type Card = Record<string, unknown> & { item_id: string };

export interface SpaceCanvasPoint {
  x: number;
  y: number;
}

export interface SpaceBoardPosition {
  x: number;
  y: number;
  width: number;
  height: number;
  z_index: number;
}

export type SpaceZoneCommandInput =
  | { action: 'create_zone'; zone_id: string; title: string; board_position: SpaceBoardPosition }
  | { action: 'rename_zone'; zone_id: string; title: string }
  | { action: 'move_zone'; zone_id: string; world_origin: SpaceCanvasPoint }
  | { action: 'dissolve_zone'; zone_id: string }
  | { action: 'put_item_in_zone'; item_id: string; target_zone_id: string; target_world_origin?: SpaceCanvasPoint | null }
  | { action: 'transfer_item_zone'; item_id: string; source_zone_id: string; target_zone_id: string; target_world_origin?: SpaceCanvasPoint | null }
  | { action: 'extract_item_from_zone'; item_id: string; source_zone_id: string; target_world_origin?: SpaceCanvasPoint | null }
  | { action: 'move_canvas_item'; item_id: string; target_world_origin: SpaceCanvasPoint };

export interface SpaceZoneDragFinishOptions {
  dragToken: string;
  expectedZoneRevision?: string;
  expectedItemRevision?: string;
  expectedZoneId?: string | null;
}

export interface PreparedSpaceZoneCommand {
  id: string;
  frame: Uint8Array<ArrayBuffer>;
  spaceId: string;
  deviceId: string;
  publicKeyB64: string;
  accessGeneration: string;
}

export interface SpaceGuestSessionIdentity {
  spaceId: string;
  deviceId: string;
  publicKeyB64: string;
}

interface CatalogZoneLike {
  zone_id: string;
  title: string;
  revision: string;
  board_x: number;
  board_y: number;
  board_width: number;
  board_height: number;
  board_z_index: number;
}

interface CatalogForZoneCommand {
  catalog_version?: number;
  zone_commands_version?: number;
  cursor_version?: number;
  drag_version?: number;
  zone_drag_version?: number;
  space_id?: string;
  access_generation?: string;
  zones: CatalogZoneLike[];
  items: Card[];
}

const rawUint64Tag = Symbol('rawUint64');
type RawUint64 = { [rawUint64Tag]: string };

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function uint64(value: unknown): value is string {
  return typeof value === 'string' && /^(0|[1-9]\d{0,19})$/.test(value) && BigInt(value) <= 18446744073709551615n;
}

function isIdentifier(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 &&
    !/[|\x00-\x1f\x7f]/.test(value) && utf8Encode(value).byteLength <= 128;
}

function isNonBlankIdentifier(value: unknown): value is string {
  return isIdentifier(value) && value.trim().length > 0;
}

function validateZoneTitle(value: unknown): string {
  if (typeof value !== 'string') throw new Error('Invalid zone title');
  const trimmed = value.trim();
  if (!trimmed || utf8Encode(trimmed).byteLength > 256 || /[\x00-\x08\x0a-\x1f]/.test(trimmed)) {
    throw new Error('Invalid zone title');
  }
  return trimmed;
}

function normalizeZero(n: number): number {
  return Object.is(n, -0) ? 0 : n;
}

function copyPoint(value: unknown, label: string): SpaceCanvasPoint {
  if (!isPlainObject(value) || typeof value.x !== 'number' || typeof value.y !== 'number' ||
      !Number.isFinite(value.x) || !Number.isFinite(value.y)) {
    throw new Error(`Invalid ${label}`);
  }
  return { x: normalizeZero(value.x), y: normalizeZero(value.y) };
}

function copyBoardPosition(value: unknown): SpaceBoardPosition {
  if (!isPlainObject(value) ||
      typeof value.x !== 'number' || typeof value.y !== 'number' ||
      typeof value.width !== 'number' || typeof value.height !== 'number' ||
      typeof value.z_index !== 'number' ||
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

function isValidCatalogGeometry(row: Record<string, unknown>): boolean {
  return typeof row.board_x === 'number' && Number.isFinite(row.board_x) &&
    typeof row.board_y === 'number' && Number.isFinite(row.board_y) &&
    typeof row.board_width === 'number' && Number.isFinite(row.board_width) && row.board_width > 0 &&
    typeof row.board_height === 'number' && Number.isFinite(row.board_height) && row.board_height > 0 &&
    typeof row.board_z_index === 'number' && Number.isSafeInteger(row.board_z_index);
}

function rawUint64(value: string): RawUint64 {
  if (!uint64(value)) throw new Error('Invalid UInt64 value');
  return { [rawUint64Tag]: value };
}

function isRawUint64(value: unknown): value is RawUint64 {
  return value !== null && typeof value === 'object' && rawUint64Tag in value;
}

function serializeJsonObject(entries: ReadonlyArray<[string, unknown]>): string {
  const parts: string[] = [];
  for (const [key, value] of entries) {
    if (value === undefined) continue;
    if (isRawUint64(value)) {
      const digits = value[rawUint64Tag];
      if (!uint64(digits)) throw new Error('Invalid UInt64 value');
      parts.push(`${JSON.stringify(key)}:${digits}`);
    } else {
      parts.push(`${JSON.stringify(key)}:${JSON.stringify(value)}`);
    }
  }
  return `{${parts.join(',')}}`;
}

function findUniqueZone(zones: CatalogZoneLike[], zoneId: unknown) {
  if (!isNonBlankIdentifier(zoneId)) throw new Error('Invalid zone_id');
  let found: CatalogZoneLike | undefined;
  for (const entry of zones) {
    if (entry?.zone_id === zoneId) {
      if (found) throw new Error('Duplicate zone in catalog');
      found = entry;
    }
  }
  if (!found || !uint64(found.revision) || found.revision === '0' ||
      !isValidCatalogGeometry(found as unknown as Record<string, unknown>)) {
    throw new Error('Unknown or invalid zone');
  }
  return { zoneId: found.zone_id, revision: found.revision };
}

function findUniqueActiveItem(items: Card[], itemId: unknown, spaceId: string, accessGeneration: string) {
  if (!isIdentifier(itemId)) throw new Error('Invalid item_id');
  let found: Card | undefined;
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
  if (!uint64(found.item_revision) || found.access_generation !== accessGeneration ||
      !isValidCatalogGeometry(found)) {
    throw new Error('Invalid item state in catalog');
  }
  if (found.zone_id != null && !isNonBlankIdentifier(found.zone_id)) {
    throw new Error('Invalid item zone_id in catalog');
  }
  return {
    itemId: found.item_id,
    revision: found.item_revision,
    zoneId: (found.zone_id as string | null | undefined) ?? null,
  };
}

export function isDragToken(value: unknown): value is string {
  if (typeof value !== 'string' || !/^[1-9]\d{0,15}$/.test(value)) return false;
  const num = Number(value);
  return Number.isSafeInteger(num) && num >= 1;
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

const ALLOWED_SIGNALING_ORIGINS = [DEFAULT_SIGNALING_ORIGIN, 'https://downdone.denbych.com'];

function parseInvitation(link: string) {
  const url = new URL(link);
  const spaceId = /^\/space\/([\w-]{8,128})$/.exec(url.pathname)?.[1];
  const inviteId = /^\?i=([\w-]{4,128})$/.exec(url.search)?.[1];
  if (!ALLOWED_SIGNALING_ORIGINS.includes(url.origin)
      || url.username || url.password || !spaceId || !inviteId || !/^#[\w-]{43}$/.test(url.hash)) {
    throw new Error('Invalid space invitation');
  }
  const secret = base64UrlDecode(url.hash.slice(1));
  if (secret.length !== 32 || base64UrlEncode(secret) !== url.hash.slice(1)) throw new Error('Invalid invite key');
  return { origin: url.origin, url: 'wss://' + url.host + '/ws/v1/spaces', spaceId, inviteId, secret };
}

function parseResumeTarget(target: { type: 'resume'; origin: string; spaceId: string }) {
  const url = new URL(target.origin);
  if (!ALLOWED_SIGNALING_ORIGINS.includes(url.origin)
      || url.username || url.password || url.search || url.hash
      || (url.pathname !== '' && url.pathname !== '/')
      || !/^[\w-]{8,128}$/.test(target.spaceId)) {
    throw new Error('Invalid resume target');
  }
  return { origin: url.origin, url: 'wss://' + url.host + '/ws/v1/spaces', spaceId: target.spaceId };
}

/**
 * Connects a guest to a space signaling room.
 * - Without `nativeAuth` or with `identityMode: 'temporary'`, creates a temporary ephemeral P-256 identity.
 * - With `nativeAuth` and `identityMode: 'auto' | 'enroll' | 'resume'`, delegates persistent identity
 *   selection, organizer pinning, and signing to Rust (private key never leaves Rust).
 */
export function joinSpaceGuest(
  target: SpaceGuestTarget, name: string, pin: string, notify: (event: SpaceGuestEvent) => void,
  openSocket: (url: string) => WebSocket = url => new WebSocket(url),
  options?: SpaceGuestJoinOptions,
) {
  const displayName = name.trim();
  const isResumeTarget = typeof target !== 'string';
  const nativeAuth = options?.nativeAuth;
  const identityMode: SpaceGuestIdentityMode = options?.identityMode ?? (isResumeTarget ? 'resume' : 'temporary');

  if (!displayName || displayName.length > 80) throw new Error('Invalid join details');
  if (isResumeTarget) {
    if (!nativeAuth || identityMode !== 'resume') throw new Error('Resume requires native auth adapter');
  } else if (!/^\d{4}$/.test(pin)) {
    throw new Error('Invalid join details');
  }
  if ((identityMode === 'enroll' || identityMode === 'resume') && !nativeAuth) {
    throw new Error('Trusted mode requires native auth adapter');
  }

  let origin: string;
  let url: string;
  let spaceId: string;
  let inviteId: string;
  let secret: Uint8Array | undefined;
  if (isResumeTarget) {
    const parsed = parseResumeTarget(target);
    origin = parsed.origin;
    url = parsed.url;
    spaceId = parsed.spaceId;
    inviteId = 'resume';
  } else {
    const parsed = parseInvitation(target);
    origin = parsed.origin;
    url = parsed.url;
    spaceId = parsed.spaceId;
    inviteId = parsed.inviteId;
    secret = parsed.secret;
  }

  let deviceId = '';
  let organizerId = '';
  let role: 'member' | 'viewer' = 'viewer';
  let challenge = '';
  let publicKeyB64 = '';
  let signingKey: CryptoKey | undefined;
  let trustedSession: { guestSessionId: string; route: 'trusted_enroll' | 'trusted_resume' } | undefined;
  let activeRoute: 'temporary_guest' | 'trusted_enroll' | 'trusted_resume' | undefined;
  let authStarted = false;
  let iceServers: StunIceServer[] | undefined;
  let ended = false;
  let endCode = '';
  let timer = setTimeout(() => end('TIMEOUT'), 30000);
  let pendingAdmission: Promise<void> | undefined;
  const ws = openSocket(url);

  function wipeCredentials() {
    if (secret) {
      zeroize(secret);
      secret = undefined;
    }
    pin = '';
  }

  function end(code: string) {
    if (ended) return;
    ended = true;
    endCode = code;
    clearTimeout(timer);
    wipeCredentials();
    const activeTrusted = trustedSession;
    trustedSession = undefined;
    activeRoute = undefined;
    publicKeyB64 = '';
    signingKey = undefined;
    if (activeTrusted && nativeAuth) {
      try {
        void Promise.resolve(
          nativeAuth.endSession({ guestSessionId: activeTrusted.guestSessionId, reason: code }),
        ).catch(() => {});
      } catch {}
    }
    try { ws.close(); } catch {}
    notify({ type: 'ended', code });
  }

  async function authenticateTemporary(nonce: string) {
    if (!secret) throw new Error('Missing invite secret');
    const localSecret = secret;
    secret = undefined;
    const tempDeviceId = crypto.randomUUID();
    const key = await crypto.subtle.importKey('raw', localSecret as BufferSource, 'AES-GCM', false, ['encrypt'])
      .finally(() => zeroize(localSecret));
    const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
    const pub = base64UrlEncode(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)));
    const iv = randomBytes(12);
    const additionalData = utf8Encode(`dd-space-pin-v1:${spaceId}:${inviteId}:${nonce}:${tempDeviceId}:${pub}`);
    const clear = utf8Encode(pin);
    pin = '';
    const encrypted = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, clear)
      .finally(() => zeroize(clear));
    if (ended) return;
    deviceId = tempDeviceId;
    publicKeyB64 = pub;
    signingKey = pair.privateKey;
    activeRoute = 'temporary_guest';
    ws.send(JSON.stringify({
      type: 'SPACE_JOIN',
      spaceId,
      inviteId,
      deviceId: tempDeviceId,
      displayName,
      isGuest: true,
      publicKeyB64: pub,
      proof: base64UrlEncode(concatBytes(iv, new Uint8Array(encrypted))),
    }));
  }

  async function authenticate(nonce: string) {
    if (authStarted || ended) return;
    authStarted = true;
    if (nativeAuth && identityMode !== 'temporary') {
      const begin = await nativeAuth.beginSession({
        spaceId,
        origin,
        mode: identityMode,
        ...(identityMode === 'resume' ? {} : { inviteId }),
        ...(options?.expectedOrganizer ? {
          expectedOrganizerDeviceId: options.expectedOrganizer.deviceId,
          expectedOrganizerPublicKeyB64: options.expectedOrganizer.publicKeyB64,
        } : {}),
      });
      if (ended) {
        if (begin.guestSessionId) {
          void Promise.resolve(nativeAuth.endSession({ guestSessionId: begin.guestSessionId, reason: endCode || 'CANCELLED' })).catch(() => {});
        }
        wipeCredentials();
        return;
      }
      if (begin.route === 'temporary_guest') {
        if (isResumeTarget) {
          wipeCredentials();
          return end('AUTH_FAILED');
        }
        await authenticateTemporary(nonce);
        return;
      }
      if ((begin.route !== 'trusted_enroll' && begin.route !== 'trusted_resume') ||
          !begin.guestSessionId || !begin.deviceId || !begin.publicKeyB64) {
        if (begin.guestSessionId) {
          void Promise.resolve(nativeAuth.endSession({ guestSessionId: begin.guestSessionId, reason: 'AUTH_FAILED' })).catch(() => {});
        }
        return end('AUTH_FAILED');
      }
      const gsId = begin.guestSessionId;
      const route = begin.route;
      const devId = begin.deviceId;
      const pub = begin.publicKeyB64;
      trustedSession = { guestSessionId: gsId, route };
      deviceId = devId;
      publicKeyB64 = pub;
      activeRoute = route;
      const effectiveInviteId = route === 'trusted_resume' ? 'resume' : inviteId;
      const membership: 'enroll' | 'resume' = route === 'trusted_resume' ? 'resume' : 'enroll';

      let proof: string | undefined;
      if (route === 'trusted_enroll') {
        if (!secret) {
          return end('AUTH_FAILED');
        }
        const localSecret = secret;
        secret = undefined;
        const key = await crypto.subtle.importKey('raw', localSecret as BufferSource, 'AES-GCM', false, ['encrypt'])
          .finally(() => zeroize(localSecret));
        const iv = randomBytes(12);
        const additionalData = utf8Encode(`dd-space-pin-v1:${spaceId}:${inviteId}:${nonce}:${devId}:${pub}`);
        const clear = utf8Encode(pin);
        pin = '';
        const encrypted = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, clear)
          .finally(() => zeroize(clear));
        proof = base64UrlEncode(concatBytes(iv, new Uint8Array(encrypted)));
      } else {
        wipeCredentials();
      }
      if (ended) return;

      const { signature } = await nativeAuth.signJoin({
        guestSessionId: gsId,
        spaceId,
        inviteId: effectiveInviteId,
        nonce,
      });
      if (ended) return;

      ws.send(JSON.stringify({
        type: 'SPACE_JOIN',
        spaceId,
        inviteId: effectiveInviteId,
        deviceId: devId,
        displayName,
        isGuest: false,
        membership,
        publicKeyB64: pub,
        signature,
        ...(proof !== undefined ? { proof } : {}),
      }));
      return;
    }
    await authenticateTemporary(nonce);
  }

  function processMessage(data: unknown) {
    if (ended) return;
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
        if ((!signingKey && !trustedSession) || !deviceId || iceServers || msg.peerId !== deviceId) return end('INVALID_PENDING');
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
      case 'SPACE_ADMITTED': {
        if ((!signingKey && !trustedSession) || !iceServers || organizerId || msg.peerId !== deviceId || !msg.organizerDeviceId
            || typeof msg.organizerDeviceId !== 'string' || msg.organizerDeviceId === deviceId
            || typeof msg.organizerPublicKeyB64 !== 'string'
            || !['member', 'viewer'].includes(msg.role)) return end('INVALID_ADMISSION');
        const admittedRole = msg.role as 'member' | 'viewer';
        const admittedOrgId = msg.organizerDeviceId;
        const admittedOrgKey = msg.organizerPublicKeyB64;
        const activeTrusted = trustedSession;
        if (activeTrusted && nativeAuth) {
          pendingAdmission = nativeAuth.confirmAdmission({
            guestSessionId: activeTrusted.guestSessionId,
            spaceId,
            role: admittedRole,
            organizerDeviceId: admittedOrgId,
            organizerPublicKeyB64: admittedOrgKey,
          }).then(() => {
            pendingAdmission = undefined;
            if (ended) return;
            organizerId = admittedOrgId;
            role = admittedRole;
            clearTimeout(timer);
            notify({
              type: 'admitted',
              role: admittedRole,
              deviceId,
              publicKeyB64,
              organizerId: admittedOrgId,
              organizerPublicKey: admittedOrgKey,
              iceServers: iceServers!,
              trustedSession: activeTrusted,
            });
          }).catch(() => {
            pendingAdmission = undefined;
            end('INVALID_ADMISSION');
          });
          break;
        }
        organizerId = admittedOrgId;
        role = admittedRole;
        clearTimeout(timer);
        notify({
          type: 'admitted',
          role: admittedRole,
          deviceId,
          publicKeyB64,
          organizerId: admittedOrgId,
          organizerPublicKey: admittedOrgKey,
          iceServers,
          ...(signingKey ? { signingKey } : {}),
        });
        break;
      }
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
  }

  ws.onclose = () => end('DISCONNECTED');
  ws.onerror = () => end('CONNECTION_FAILED');
  ws.onmessage = ({ data }) => {
    const active = pendingAdmission;
    if (active) {
      pendingAdmission = active.then(() => {
        try { processMessage(data); } catch { end('INVALID_MESSAGE'); }
      });
      return;
    }
    try { processMessage(data); } catch { end('INVALID_MESSAGE'); }
  };

  function relay(payload: Record<string, unknown>) {
    if (!organizerId || ended) throw new Error('Not admitted');
    ws.send(JSON.stringify({ ...payload, spaceId, toPeerId: organizerId }));
  }

  return {
    spaceId,
    close: (code = 'CANCELLED') => end(code),
    route: () => activeRoute,
    sessionIdentity(): SpaceGuestSessionIdentity | undefined {
      if (ended || !organizerId || !publicKeyB64 || !deviceId) return undefined;
      return { spaceId, deviceId, publicKeyB64 };
    },
    async signZoneCommand(
      catalog: CatalogForZoneCommand,
      command: SpaceZoneCommandInput,
      options?: SpaceZoneDragFinishOptions,
    ): Promise<PreparedSpaceZoneCommand> {
      const activeTrusted = trustedSession;
      if (ended || !organizerId || (!signingKey && !activeTrusted) || !publicKeyB64 || role !== 'member') {
        throw new Error('Only admitted members may edit zones');
      }
      if (!isNonBlankIdentifier(spaceId) || !isNonBlankIdentifier(deviceId)) {
        throw new Error('Invalid session identifiers');
      }
      if (!isPlainObject(catalog) || catalog.catalog_version !== 2 || catalog.zone_commands_version !== 1 ||
          catalog.space_id !== spaceId || !uint64(catalog.access_generation) ||
          !Array.isArray(catalog.zones) || !Array.isArray(catalog.items)) {
        throw new Error('Invalid catalog v2 snapshot for zone commands');
      }
      const accessGeneration = catalog.access_generation;
      if (!isPlainObject(command) || typeof command.action !== 'string') {
        throw new Error('Invalid zone command');
      }
      const action = command.action;
      const hasDragOptions = options !== undefined;
      let dragToken: string | undefined;
      if (hasDragOptions) {
        if (!isPlainObject(options)) throw new Error('Invalid drag finish options');
        if (!isDragToken(options.dragToken)) throw new Error('Invalid drag token');
        dragToken = options.dragToken;
        if (action !== 'move_zone' && action !== 'move_canvas_item') {
          throw new Error('drag_token is only allowed for move_zone and move_canvas_item');
        }
        if (catalog.cursor_version !== 1 || catalog.drag_version !== 1 || catalog.zone_drag_version !== 1) {
          throw new Error('Catalog does not support zone drag');
        }
      }
      let targetItemId: string | undefined;
      let baseItemRevision: string;
      let payloadJson: string;
      let nativeZoneArgs: Omit<Parameters<SpaceGuestNativeAuthAdapter['signZoneCommand']>[0], 'guestSessionId' | 'spaceId' | 'accessGeneration' | 'action' | 'targetItemId' | 'baseItemRevision' | 'dragToken'> = {};

      switch (action) {
        case 'create_zone': {
          const zoneId = command.zone_id;
          if (!isNonBlankIdentifier(zoneId)) throw new Error('Invalid zone_id');
          if (catalog.zones.some(z => z?.zone_id === zoneId)) throw new Error('Zone already exists');
          const title = validateZoneTitle(command.title);
          const boardPosition = copyBoardPosition(command.board_position);
          targetItemId = undefined;
          baseItemRevision = '0';
          nativeZoneArgs = { zoneId, title, boardPosition };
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
          nativeZoneArgs = { zoneId: zone.zoneId, baseZoneRevision: zone.revision, title };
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
          nativeZoneArgs = { zoneId: zone.zoneId, baseZoneRevision: zone.revision, worldOrigin };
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
          nativeZoneArgs = { zoneId: zone.zoneId, baseZoneRevision: zone.revision };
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
          nativeZoneArgs = {
            targetZoneId: targetZone.zoneId,
            baseTargetZoneRevision: targetZone.revision,
            ...(targetWorldOrigin ? { targetWorldOrigin } : {}),
          };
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
          nativeZoneArgs = {
            sourceZoneId: sourceZone.zoneId,
            baseSourceZoneRevision: sourceZone.revision,
            targetZoneId: targetZone.zoneId,
            baseTargetZoneRevision: targetZone.revision,
            ...(targetWorldOrigin ? { targetWorldOrigin } : {}),
          };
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
          nativeZoneArgs = {
            sourceZoneId: sourceZone.zoneId,
            baseSourceZoneRevision: sourceZone.revision,
            ...(targetWorldOrigin ? { targetWorldOrigin } : {}),
          };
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
          let expectedZoneId: string | undefined;
          let baseZoneRevision: RawUint64 | undefined;
          let resolvedZoneRev: string | undefined;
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
          nativeZoneArgs = {
            ...(expectedZoneId !== undefined && resolvedZoneRev !== undefined
              ? { expectedZoneId, baseZoneRevision: resolvedZoneRev }
              : {}),
            targetWorldOrigin,
          };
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

      const activePub = publicKeyB64;
      const activeDev = deviceId;
      if (activeTrusted && nativeAuth) {
        const res = await nativeAuth.signZoneCommand({
          guestSessionId: activeTrusted.guestSessionId,
          spaceId,
          accessGeneration,
          action,
          ...(targetItemId !== undefined ? { targetItemId } : {}),
          baseItemRevision,
          ...nativeZoneArgs,
          ...(dragToken !== undefined ? { dragToken } : {}),
        });
        if (ended || !organizerId || trustedSession !== activeTrusted ||
            deviceId !== activeDev || publicKeyB64 !== activePub || role !== 'member') {
          throw new Error('Guest session changed during signing');
        }
        const frame = utf8Encode(res.frameJson);
        if (frame.byteLength > 4096) throw new Error('Zone command frame too large');
        return {
          id: res.id,
          frame,
          spaceId: res.spaceId,
          deviceId: res.deviceId,
          publicKeyB64: res.publicKeyB64,
          accessGeneration: res.accessGeneration,
        };
      }

      const activeKey = signingKey!;
      const opId = 'op-' + crypto.randomUUID();
      const createdAtMs = Date.now();
      const digest = await crypto.subtle.digest('SHA-256', utf8Encode(payloadJson));
      const canonical = [opId, spaceId, deviceId, baseItemRevision, action, targetItemId ?? '',
        accessGeneration, createdAtMs, bytesToHex(new Uint8Array(digest))].join('|');
      const signed = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, activeKey,
        utf8Encode('DownDone-Space-Op-v1\0' + canonical));
      if (ended || !organizerId || signingKey !== activeKey || publicKeyB64 !== activePub || role !== 'member') {
        throw new Error('Guest session changed during signing');
      }
      const signatureB64 = base64UrlEncode(new Uint8Array(signed));
      const operation = serializeJsonObject([
        ['op_id', opId],
        ['space_id', spaceId],
        ['author_device_id', deviceId],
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
      const frame = utf8Encode(JSON.stringify(envelope));
      if (frame.byteLength > 4096) throw new Error('Zone command frame too large');
      return { id: opId, frame, spaceId, deviceId, publicKeyB64: activePub, accessGeneration };
    },
    async signMove(item: Card, x: number, y: number, dragToken?: string) {
      const activeTrusted = trustedSession;
      if (ended || !organizerId || (!signingKey && !activeTrusted) || !canMoveCard(role, item) ||
          !Number.isFinite(x) || !Number.isFinite(y)) throw new Error('Card cannot be moved');
      if (dragToken !== undefined && (!isDragToken(dragToken) || Math.abs(x) > 1e7 || Math.abs(y) > 1e7)) {
        throw new Error('Invalid drag finish parameters');
      }
      const activePub = publicKeyB64;
      const activeDev = deviceId;
      const base = item.item_revision as string;
      const generation = item.access_generation as string;
      const position = {
        x: normalizeZero(x),
        y: normalizeZero(y),
        width: item.board_width as number,
        height: item.board_height as number,
        z_index: item.board_z_index as number,
      };
      if (activeTrusted && nativeAuth) {
        const res = await nativeAuth.signMove({
          guestSessionId: activeTrusted.guestSessionId,
          spaceId,
          itemId: item.item_id,
          baseItemRevision: base,
          accessGeneration: generation,
          x: position.x,
          y: position.y,
          width: position.width,
          height: position.height,
          zIndex: position.z_index,
          ...(dragToken !== undefined ? { dragToken } : {}),
        });
        if (ended || !organizerId || trustedSession !== activeTrusted ||
            deviceId !== activeDev || publicKeyB64 !== activePub || role !== 'member') {
          throw new Error('Guest disconnected');
        }
        const frame = utf8Encode(res.frameJson);
        if (frame.byteLength > 4096) throw new Error('Move frame too large');
        return { id: res.id, frame };
      }
      const activeKey = signingKey!;
      const fields = {
        op_id: 'op-' + crypto.randomUUID(), space_id: spaceId, author_device_id: deviceId,
        action: 'move_item', target_item_id: item.item_id, created_at_ms: Date.now(),
        payload_json: JSON.stringify({ board_position: position }),
      };
      const digest = await crypto.subtle.digest('SHA-256', utf8Encode(fields.payload_json));
      const canonical = [fields.op_id, spaceId, deviceId, base, fields.action, fields.target_item_id,
        generation, fields.created_at_ms, bytesToHex(new Uint8Array(digest))].join('|');
      const signed = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, activeKey,
        utf8Encode('DownDone-Space-Op-v1\0' + canonical));
      if (ended || !organizerId || signingKey !== activeKey || publicKeyB64 !== activePub || role !== 'member') {
        throw new Error('Guest disconnected');
      }
      const signature_b64 = base64UrlEncode(new Uint8Array(signed));
      // Preserve the exact decimal bytes for native UInt64 fields, even above Number.MAX_SAFE_INTEGER.
      const operation = JSON.stringify({ ...fields, signature_b64 }).slice(0, -1) +
        `,"base_item_revision":${base},"access_generation":${generation}}`;
      const envelope = dragToken !== undefined
        ? { type: 'SPACE_MOVE', operation, drag_token: dragToken }
        : { type: 'SPACE_MOVE', operation };
      const frame = utf8Encode(JSON.stringify(envelope));
      if (frame.byteLength > 4096) throw new Error('Move frame too large');
      return { id: fields.op_id, frame };
    },
    answer: (sdp: string) => {
      if (!organizerId || ended) throw new Error('Not admitted');
      const activeTrusted = trustedSession;
      if (activeTrusted && nativeAuth) {
        return nativeAuth.signAnswer({
          guestSessionId: activeTrusted.guestSessionId,
          spaceId,
          sdp,
        }).then(({ signature }) => {
          if (ended || !organizerId || trustedSession !== activeTrusted) throw new Error('Not admitted');
          relay({ type: 'SPACE_ANSWER', sdp, signature });
        });
      }
      if (!signingKey) throw new Error('Not admitted');
      const message = utf8Encode(`dd-space-answer-v1:${spaceId}:${challenge}:${deviceId}:${sdp}`);
      return crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, signingKey, message)
        .then(raw => {
          if (ended || !organizerId) throw new Error('Not admitted');
          relay({ type: 'SPACE_ANSWER', sdp, signature: base64UrlEncode(new Uint8Array(raw)) });
        });
    },
    sendIce: ({ candidate, sdpMid, sdpMLineIndex }: RTCIceCandidateInit) =>
      relay({ type: 'SPACE_ICE_CANDIDATE', candidate, sdpMid, sdpMLineIndex }),
  };
}
