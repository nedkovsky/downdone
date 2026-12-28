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
  let publicKeyB64 = '';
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
    publicKeyB64 = '';
    signingKey = undefined;
    ws.close();
    notify({ type: 'ended', code });
  }

  async function authenticate(nonce: string) {
    const key = await crypto.subtle.importKey('raw', secret, 'AES-GCM', false, ['encrypt']);
    zeroize(secret);
    const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
    const pub = base64UrlEncode(new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)));
    const iv = randomBytes(12);
    const additionalData = utf8Encode(`dd-space-pin-v1:${spaceId}:${inviteId}:${nonce}:${deviceId}:${pub}`);
    const clear = utf8Encode(pin);
    pin = '';
    const encrypted = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData }, key, clear)
      .finally(() => zeroize(clear));
    if (ended) return;
    publicKeyB64 = pub;
    signingKey = pair.privateKey;
    ws.send(JSON.stringify({ type: 'SPACE_JOIN', spaceId, inviteId, deviceId, displayName, isGuest: true,
      publicKeyB64: pub, proof: base64UrlEncode(concatBytes(iv, new Uint8Array(encrypted))) }));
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
    sessionIdentity(): SpaceGuestSessionIdentity | undefined {
      if (ended || !organizerId || !publicKeyB64) return undefined;
      return { spaceId, deviceId, publicKeyB64 };
    },
    async signZoneCommand(
      catalog: CatalogForZoneCommand,
      command: SpaceZoneCommandInput,
      options?: SpaceZoneDragFinishOptions,
    ): Promise<PreparedSpaceZoneCommand> {
      if (ended || !organizerId || !signingKey || !publicKeyB64 || role !== 'member') {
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

      const activeKey = signingKey;
      const activePub = publicKeyB64;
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
      if (ended || !organizerId || !signingKey || !canMoveCard(role, item) ||
          !Number.isFinite(x) || !Number.isFinite(y)) throw new Error('Card cannot be moved');
      if (dragToken !== undefined && (!isDragToken(dragToken) || Math.abs(x) > 1e7 || Math.abs(y) > 1e7)) {
        throw new Error('Invalid drag finish parameters');
      }
      const activeKey = signingKey;
      const activePub = publicKeyB64;
      const base = item.item_revision;
      const generation = item.access_generation;
      const position = {
        x: normalizeZero(x),
        y: normalizeZero(y),
        width: item.board_width,
        height: item.board_height,
        z_index: item.board_z_index,
      };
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
      if (!organizerId || !signingKey || ended) throw new Error('Not admitted');
      const message = utf8Encode(`dd-space-answer-v1:${spaceId}:${challenge}:${deviceId}:${sdp}`);
      return crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, signingKey, message)
        .then(raw => relay({ type: 'SPACE_ANSWER', sdp, signature: base64UrlEncode(new Uint8Array(raw)) }));
    },
    sendIce: ({ candidate, sdpMid, sdpMLineIndex }: RTCIceCandidateInit) =>
      relay({ type: 'SPACE_ICE_CANDIDATE', candidate, sdpMid, sdpMLineIndex }),
  };
}
