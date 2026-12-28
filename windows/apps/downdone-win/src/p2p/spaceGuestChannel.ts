import { connectCursorGuest, type CursorEvent } from '../../../../../Server/signaling/public/assets/space-cursor.js';
import { createCatalogReader, type SpaceCatalog } from '../../../../../Server/signaling/public/assets/space-catalog.js';
import { joinSpaceGuest } from './spaceGuest.ts';
import type {
  PreparedSpaceZoneCommand,
  SpaceBoardPosition,
  SpaceCanvasPoint,
  SpaceGuestEvent,
  SpaceZoneCommandInput,
} from './spaceGuest.ts';

export { canMoveCard } from './spaceGuest.ts';
export type {
  PreparedSpaceZoneCommand,
  SpaceBoardPosition,
  SpaceCanvasPoint,
  SpaceCatalog,
  SpaceZoneCommandInput,
};

type MoveStatus = 'applied' | 'duplicate' | 'conflict' | 'denied';
export type SpaceZoneCommandStatus = MoveStatus;
export interface SpaceZoneCommandOutcome {
  id: string;
  status: SpaceZoneCommandStatus | 'timeout' | 'unknown';
  revision?: string;
  prepared: PreparedSpaceZoneCommand;
  synced: boolean;
}
export interface SpaceGuestOptions {
  zoneTimeoutMs?: number;
  zoneSyncFallbackMs?: number;
}
export type GuestChannelEvent =
  | { type: 'checking' | 'waitingForApproval' }
  | { type: 'admitted'; role: 'member' | 'viewer' }
  | { type: 'catalog'; catalog: SpaceCatalog }
  | { type: 'cursor'; cursor: CursorEvent }
  | { type: 'moveResult'; id: string; status: MoveStatus | 'timeout' }
  | { type: 'zoneResult'; id: string; status: SpaceZoneCommandStatus | 'timeout' | 'unknown'; revision?: string; synced: boolean }
  | { type: 'ended'; code: string };

const utf8 = new TextEncoder();
const UINT64_RE = /^(0|[1-9]\d{0,19})$/;
const VALID_STATUSES = new Set<SpaceZoneCommandStatus>(['applied', 'duplicate', 'conflict', 'denied']);

function isUint64(value: unknown): value is string {
  return typeof value === 'string' && UINT64_RE.test(value) && BigInt(value) <= 18446744073709551615n;
}

function isNonBlankIdentifier(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 && value.trim().length > 0 &&
    !/[|\x00-\x1f\x7f]/.test(value) && utf8.encode(value).byteLength <= 128;
}

function parseSpaceZoneResult(
  page: Record<string, unknown>,
  byteLength: number,
): { id: string; status: SpaceZoneCommandStatus; revision?: string } | null {
  if (!Number.isFinite(byteLength) || byteLength > 512) return null;
  if (!isNonBlankIdentifier(page.id) || typeof page.status !== 'string' ||
      !VALID_STATUSES.has(page.status as SpaceZoneCommandStatus)) {
    return null;
  }
  const status = page.status as SpaceZoneCommandStatus;
  if (status === 'denied') {
    if ('revision' in page) return null;
    return { id: page.id, status: 'denied' };
  }
  if (!isUint64(page.revision)) return null;
  return { id: page.id, status, revision: page.revision };
}

function invalid(): never { throw new Error('Invalid catalog page'); }

export function catalogReader(
  send: (frame: Uint8Array<ArrayBuffer>) => void, publish: (snapshot: SpaceCatalog) => void,
  moveResult?: (id: string, status: MoveStatus) => void, spaceId?: string, maxFrameBytes?: number,
  zoneResult?: (result: { id: string; status: SpaceZoneCommandStatus; revision?: string }) => void,
) {
  const reader = createCatalogReader(send, publish, spaceId, maxFrameBytes);
  return {
    currentItem: reader.currentItem,
    currentCatalog: reader.currentCatalog,
    canSendZoneCommands: reader.canSendZoneCommands,
    refresh: reader.refresh,
    read(data: unknown) {
      const page = reader.read(data) as Record<string, unknown> | undefined;
      if (page === undefined) return;
      if (page?.type === 'SPACE_ZONE_RESULT') {
        const byteLength = data instanceof ArrayBuffer ? data.byteLength : Infinity;
        const parsed = parseSpaceZoneResult(page, byteLength);
        if (parsed) zoneResult?.(parsed);
        return;
      }
      if (page?.type !== 'SPACE_MOVE_RESULT' || typeof page.id !== 'string' || !page.status ||
          !['applied', 'duplicate', 'conflict', 'denied'].includes(page.status as string)) invalid();
      moveResult?.(page.id, page.status as MoveStatus);
    },
  };
}

const relay = /\btyp\s+relay\b/i;

/** One admitted organizer, one reliable ordered catalog channel. No UI or disk persistence. */
export function connectSpaceGuest(
  link: string, name: string, pin: string, notify: (event: GuestChannelEvent) => void,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
  openSocket?: (url: string) => WebSocket,
  options?: SpaceGuestOptions,
) {
  const zoneTimeoutMs = options?.zoneTimeoutMs ?? 10000;
  const zoneSyncFallbackMs = options?.zoneSyncFallbackMs ?? 50;
  let pc: RTCPeerConnection | undefined;
  let channel: RTCDataChannel | undefined;
  let cursors: ReturnType<typeof connectCursorGuest> | undefined;
  let reader: ReturnType<typeof catalogReader> | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let role: 'member' | 'viewer' = 'viewer';
  let signing = false;
  let zoneSigning = false;
  let latestRevision = -1n;
  let epoch = 0;
  let pendingMove: { id: string; timer: ReturnType<typeof setTimeout> } | undefined;
  let pendingZone: {
    id: string;
    channel: RTCDataChannel;
    prepared: PreparedSpaceZoneCommand;
    ack?: { status: SpaceZoneCommandStatus; revision?: string };
    targetRevision: bigint;
    ackTimer?: ReturnType<typeof setTimeout>;
    syncTimer?: ReturnType<typeof setTimeout>;
    resolve: (outcome: SpaceZoneCommandOutcome) => void;
  } | undefined;
  let ended = false;
  let remoteReady = false;
  let queue = Promise.resolve();
  const early: RTCIceCandidateInit[] = [];
  const signal = joinSpaceGuest(link, name, pin, handle, openSocket);
  function clearZoneTimers(entry: NonNullable<typeof pendingZone>) {
    clearTimeout(entry.ackTimer);
    clearTimeout(entry.syncTimer);
    entry.ackTimer = entry.syncTimer = undefined;
  }
  function settleZone(entry: NonNullable<typeof pendingZone>, outcome: SpaceZoneCommandOutcome, emit = true) {
    if (pendingZone !== entry) return;
    clearZoneTimers(entry);
    pendingZone = undefined;
    if (emit) {
      notify({
        type: 'zoneResult',
        id: outcome.id,
        status: outcome.status,
        ...(outcome.revision !== undefined ? { revision: outcome.revision } : {}),
        synced: outcome.synced,
      });
    }
    entry.resolve(outcome);
  }
  function end(code: string) {
    if (ended) return;
    ended = true;
    epoch += 1;
    clearTimeout(timer);
    clearTimeout(pendingMove?.timer);
    pendingMove = undefined;
    const activeZone = pendingZone;
    early.length = 0;
    cursors?.close();
    reader = undefined;
    channel?.close();
    pc?.close();
    signal.close();
    if (activeZone) {
      settleZone(activeZone, {
        id: activeZone.id,
        status: activeZone.ack ? activeZone.ack.status : 'unknown',
        ...(activeZone.ack?.revision !== undefined ? { revision: activeZone.ack.revision } : {}),
        prepared: activeZone.prepared,
        synced: false,
      });
    }
    notify({ type: 'ended', code });
  }
  function watch() {
    clearTimeout(timer);
    timer = setTimeout(() => end('SPACE_SYNC_TIMEOUT'), 30000);
  }
  function accept(dc: RTCDataChannel) {
    if (ended || channel || dc.label !== 'downdone-space-v1' || !dc.ordered ||
        dc.maxRetransmits !== null || dc.maxPacketLifeTime !== null) {
      dc.close();
      return;
    }
    channel = dc;
    dc.binaryType = 'arraybuffer';
    const open = () => {
      if (ended || reader) return;
      reader = catalogReader(frame => {
        watch();
        dc.send(frame);
      }, catalog => {
        clearTimeout(timer);
        if (isUint64(catalog.revision)) {
          const rev = BigInt(catalog.revision);
          if (rev > latestRevision) latestRevision = rev;
        }
        cursors?.sync(catalog);
        notify({ type: 'catalog', catalog });
        const entry = pendingZone;
        if (entry?.ack && latestRevision >= entry.targetRevision) {
          settleZone(entry, {
            id: entry.id,
            status: entry.ack.status,
            revision: entry.ack.revision,
            prepared: entry.prepared,
            synced: true,
          });
        }
      }, finishMove, signal.spaceId, pc?.sctp?.maxMessageSize || 65536, result => {
        finishZone(dc, result);
      });
      refresh();
    };
    dc.onopen = open;
    dc.onmessage = ({ data }) => {
      if (ended) return;
      try {
        if (!reader) invalid();
        reader.read(data);
      } catch { end('INVALID_CATALOG'); }
    };
    dc.onclose = () => end('CHANNEL_CLOSED');
    dc.onerror = () => end('CHANNEL_ERROR');
    if (dc.readyState === 'open') open();
  }
  function refresh() {
    try { reader?.refresh(); } catch { end('CHANNEL_ERROR'); }
  }
  function handle(event: SpaceGuestEvent) {
    if (ended) return;
    if (event.type === 'ended') return end(event.code);
    if (event.type === 'checking' || event.type === 'waitingForApproval') return notify(event);
    if (event.type === 'admitted') {
      watch();
      role = event.role;
      // joinSpaceGuest validates all ICE servers before emitting admission.
      const peer = createPeer({ iceServers: event.iceServers });
      pc = peer;
      cursors = connectCursorGuest({
        pc: peer, selfId: event.deviceId, role, spaceId: signal.spaceId,
        current: () => !ended && pc === peer && channel?.readyState === 'open',
        onCursor: cursor => notify({ type: 'cursor', cursor }),
      });
      peer.ondatachannel = e => accept(e.channel);
      peer.onconnectionstatechange = () => {
        if (peer.connectionState === 'failed' || peer.connectionState === 'closed') end('CONNECTION_FAILED');
      };
      peer.onicecandidate = ({ candidate }) => {
        if (ended || !candidate?.candidate || relay.test(candidate.candidate)) return;
        try { signal.sendIce(candidate); } catch { end('SIGNALING_ERROR'); }
      };
      return notify({ type: 'admitted', role: event.role });
    }
    queue = queue.then(async () => {
      if (ended || !pc) return;
      if (event.type === 'ice') {
        if (!event.candidate.candidate || relay.test(event.candidate.candidate)) return;
        if (remoteReady) await pc.addIceCandidate(event.candidate);
        else if (early.length < 64) early.push(event.candidate);
        else end('TOO_MANY_CANDIDATES');
      } else if (event.type === 'offer') {
        if (remoteReady || relay.test(event.sdp)) return end('INVALID_OFFER');
        await pc.setRemoteDescription({ type: 'offer', sdp: event.sdp });
        if (ended) return;
        remoteReady = true;
        for (const candidate of early.splice(0)) await pc.addIceCandidate(candidate);
        const answer = await pc.createAnswer();
        if (ended) return;
        await pc.setLocalDescription(answer);
        if (!ended && pc.localDescription) await signal.answer(pc.localDescription.sdp);
      }
    }).catch(() => end('NEGOTIATION_FAILED'));
  }
  function finishMove(id: string, status: MoveStatus | 'timeout') {
    if (ended || pendingMove?.id !== id) return;
    clearTimeout(pendingMove.timer);
    pendingMove = undefined;
    if (status !== 'applied') refresh();
    if (!ended) notify({ type: 'moveResult', id, status });
  }
  async function move(item: SpaceCatalog['items'][number], x: number, y: number) {
    if (ended || signing || pendingMove || zoneSigning || pendingZone || channel?.readyState !== 'open' || !reader?.currentItem(item)) {
      throw new Error('Card is unavailable or a move is pending');
    }
    signing = true;
    try {
      const { id, frame } = await signal.signMove(item, x, y);
      if (ended || zoneSigning || pendingZone || channel.readyState !== 'open' || !reader.currentItem(item)) {
        throw new Error('Card changed');
      }
      pendingMove = { id, timer: setTimeout(() => finishMove(id, 'timeout'), 10000) };
      try { channel.send(frame); } catch (error) {
        clearTimeout(pendingMove.timer);
        pendingMove = undefined;
        throw error;
      }
      return id;
    } finally {
      signing = false;
    }
  }
  function finishZone(sourceChannel: RTCDataChannel, result: { id: string; status: SpaceZoneCommandStatus; revision?: string }) {
    const entry = pendingZone;
    if (ended || !entry || entry.ack || sourceChannel !== entry.channel || result.id !== entry.id) return;
    if (result.status === 'denied') {
      return settleZone(entry, { id: entry.id, status: 'denied', prepared: entry.prepared, synced: true });
    }
    const targetRev = BigInt(result.revision!);
    if (result.status === 'conflict') {
      const synced = latestRevision >= targetRev;
      if (!synced) refresh();
      return settleZone(entry, {
        id: entry.id, status: 'conflict', revision: result.revision, prepared: entry.prepared, synced,
      });
    }
    if (latestRevision >= targetRev) {
      return settleZone(entry, {
        id: entry.id, status: result.status, revision: result.revision, prepared: entry.prepared, synced: true,
      });
    }
    entry.ack = { status: result.status, revision: result.revision };
    entry.targetRevision = targetRev;
    if (result.status === 'duplicate') {
      refresh();
    } else {
      entry.syncTimer = setTimeout(() => {
        if (pendingZone === entry && entry.ack && latestRevision < entry.targetRevision) {
          refresh();
        }
      }, zoneSyncFallbackMs);
    }
  }
  function zoneFrameLimit() {
    const raw = pc?.sctp?.maxMessageSize;
    const sctp = typeof raw === 'number' && Number.isFinite(raw) && raw > 0 ? Math.floor(raw) : 65536;
    return Math.min(4096, sctp);
  }
  function canSendZoneCommands() {
    return !ended && role === 'member' && channel?.readyState === 'open' &&
      !signing && !pendingMove && !zoneSigning && !pendingZone && !!signal.sessionIdentity() && reader?.canSendZoneCommands() === true;
  }
  function dispatchPreparedZone(prepared: PreparedSpaceZoneCommand, dc: RTCDataChannel, startEpoch: number): Promise<SpaceZoneCommandOutcome> {
    if (prepared.frame.byteLength === 0 || prepared.frame.byteLength > zoneFrameLimit()) {
      throw new Error('Zone command frame exceeds channel limit');
    }
    if (ended || signing || pendingMove || epoch !== startEpoch || channel !== dc || dc.readyState !== 'open') {
      throw new Error('Channel changed before send');
    }
    return new Promise((resolve, reject) => {
      const entry: NonNullable<typeof pendingZone> = {
        id: prepared.id,
        channel: dc,
        prepared,
        targetRevision: -1n,
        resolve,
      };
      pendingZone = entry;
      try {
        dc.send(prepared.frame);
      } catch (error) {
        if (pendingZone === entry) pendingZone = undefined;
        reject(error);
        return;
      }
      entry.ackTimer = setTimeout(() => {
        if (pendingZone !== entry) return;
        refresh();
        if (entry.ack) {
          settleZone(entry, {
            id: entry.id,
            status: entry.ack.status,
            revision: entry.ack.revision,
            prepared: entry.prepared,
            synced: latestRevision >= entry.targetRevision,
          });
        } else {
          settleZone(entry, { id: entry.id, status: 'timeout', prepared: entry.prepared, synced: false });
        }
      }, zoneTimeoutMs);
    });
  }
  async function sendZoneCommand(command: SpaceZoneCommandInput): Promise<SpaceZoneCommandOutcome> {
    const identity = signal.sessionIdentity();
    const dc = channel;
    const catalog = reader?.currentCatalog();
    if (ended || role !== 'member' || !identity || dc?.readyState !== 'open' ||
        signing || pendingMove || zoneSigning || pendingZone || reader?.canSendZoneCommands() !== true || !catalog) {
      throw new Error('Zone commands are unavailable');
    }
    const startEpoch = epoch;
    const accessGeneration = catalog.access_generation!;
    zoneSigning = true;
    let built: PreparedSpaceZoneCommand;
    try {
      built = await signal.signZoneCommand(catalog, command);
    } finally {
      zoneSigning = false;
    }
    const currentIdentity = signal.sessionIdentity();
    const currentCatalog = reader?.currentCatalog();
    if (ended || signing || pendingMove || epoch !== startEpoch || role !== 'member' || !currentIdentity ||
        channel !== dc || dc.readyState !== 'open' || pendingZone ||
        reader?.canSendZoneCommands() !== true || !currentCatalog ||
        currentIdentity.spaceId !== identity.spaceId ||
        currentIdentity.deviceId !== identity.deviceId ||
        currentIdentity.publicKeyB64 !== identity.publicKeyB64 ||
        currentCatalog.access_generation !== accessGeneration) {
      throw new Error('Session or catalog changed during signing');
    }
    const prepared: PreparedSpaceZoneCommand = {
      ...built,
      frame: new Uint8Array(built.frame) as Uint8Array<ArrayBuffer>,
    };
    return dispatchPreparedZone(prepared, dc, startEpoch);
  }
  async function retryZoneCommand(prepared: PreparedSpaceZoneCommand): Promise<SpaceZoneCommandOutcome> {
    if (!prepared || !isNonBlankIdentifier(prepared.id) || !(prepared.frame instanceof Uint8Array) ||
        !isNonBlankIdentifier(prepared.spaceId) || !isNonBlankIdentifier(prepared.deviceId) ||
        typeof prepared.publicKeyB64 !== 'string' || !prepared.publicKeyB64 ||
        !isUint64(prepared.accessGeneration)) {
      throw new Error('Invalid prepared zone command');
    }
    const identity = signal.sessionIdentity();
    const dc = channel;
    const catalog = reader?.currentCatalog();
    if (ended || role !== 'member' || !identity || dc?.readyState !== 'open' ||
        signing || pendingMove || zoneSigning || pendingZone || reader?.canSendZoneCommands() !== true || !catalog) {
      throw new Error('Zone commands are unavailable');
    }
    if (prepared.spaceId !== identity.spaceId || prepared.deviceId !== identity.deviceId ||
        prepared.publicKeyB64 !== identity.publicKeyB64 ||
        prepared.accessGeneration !== catalog.access_generation) {
      throw new Error('Prepared zone command does not match the active session');
    }
    const snapshot: PreparedSpaceZoneCommand = {
      id: prepared.id,
      frame: new Uint8Array(prepared.frame) as Uint8Array<ArrayBuffer>,
      spaceId: prepared.spaceId,
      deviceId: prepared.deviceId,
      publicKeyB64: prepared.publicKeyB64,
      accessGeneration: prepared.accessGeneration,
    };
    return dispatchPreparedZone(snapshot, dc, epoch);
  }
  return {
    close: () => end('CANCELLED'), refresh, move, canSendZoneCommands, sendZoneCommand, retryZoneCommand,
    publishCursor: (x: number, y: number) => cursors?.publish(x, y) ?? false,
    hideCursor: () => cursors?.hide() ?? false,
  };
}
