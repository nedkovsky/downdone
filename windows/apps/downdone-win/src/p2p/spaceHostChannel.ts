import { trackSpaceActivity } from './spaceDownloads.ts';
import { createFileDownloads, type Chunk, type DownloadSnapshot } from '../../../../../Server/signaling/public/assets/space-transfer.js';
import {
  createDirectLink, validateDirectSignal, verifyDirectSignal, verifyGrant,
  type DirectSignal, type DirectGrant,
} from '../../../../../Server/signaling/public/assets/space-direct.js';
import {
  childDisplayPosition,
  createDragHost,
  decodeDragBegin,
  decodeDragCancel,
  decodeDragPreview,
  decodeDragSubscribe,
  isDragPreviewFrame,
  type DragGrant,
  type DragTarget,
} from '../../../../../Server/signaling/public/assets/space-drag.js';
import {
  buildDeltaFrames,
  computeSnapshotPageRanges,
  decodeInvalidateFrame,
  decodeReportFrame,
  decodeSubscribeFrame,
  encodeSessionFrame,
  encodeSnapshotFrame,
  FILE_STATUS_LIMITS,
  FILE_STATUS_TYPES,
  isValidPublicEntry,
  peekFileStatusMessageType,
  toLiveFileStatus,
  type FileStatusInvalidateItem,
  type FileStatusPublicEntry,
  type FileStatusReportItem,
  type SpaceFileStatusEvent,
  type SpaceLiveFileStatus,
} from '../../../../../Server/signaling/public/assets/space-file-status.js';
import { createSpaceCursorHost, type CursorLink, type CursorPolicy } from './spaceCursorHost.ts';
import { isDragToken } from './spaceGuest.ts';
import { utf8Decode, utf8Encode, validateStunOnlyIceServers } from './crypto.ts';
import type { SpaceHostEvent, startSpaceHost } from './spaceHost.ts';

type Signal = Pick<Awaited<ReturnType<typeof startSpaceHost>>, 'offer' | 'sendIce'>;
type PendingStatusSnapshot = {
  snapshotId: bigint;
  statusSeq: string;
  accessGeneration: string;
  entries: FileStatusPublicEntry[];
  pageRanges: Array<{ start: number; end: number }>;
  nextPageIndex: number;
};

type Channel = {
  binding: string;
  pc: RTCPeerConnection;
  dc: RTCDataChannel;
  peerKey: string;
  receive: (event: Extract<SpaceHostEvent, { type: 'answer' | 'ice' }>) => void;
  timer: ReturnType<typeof setTimeout>;
  notified?: bigint;
  cursor?: CursorLink;
  cursorSupported?: boolean;
  dragSupported?: boolean;
  zoneDragSupported?: boolean;
  transferSupported?: boolean;
  transferSubscribed?: boolean;
  directSupported?: boolean;
  directSubscribed?: boolean;
  fileStatusSupported?: boolean;
  fileStatusSubscribed?: boolean;
  fileStatusCheckSessionId?: string;
  fileStatusGeneration?: string;
  fileStatusPendingSnapshot?: PendingStatusSnapshot;
  fileStatusQueue: Array<Uint8Array<ArrayBuffer>>;
  fileStatusQueueHead: number;
  fileStatusQueueBytes: number;
  fileStatusNeedsResync?: boolean;
  fileStatusMaxFrameBytes: number;
  fileStatusQueuedFrames: number;
  fileStatusChain: Promise<void>;
  dragSubscribed?: boolean;
  zoneDragSubscribed?: boolean;
  lastPreview?: bigint;
  completed?: boolean;
  sentRevision?: bigint;
  sentGeneration?: string;
  catalogVersion?: 1 | 2;
  draining?: boolean;
  notifyChain: Promise<void>;
};
export type PageRequest = {
  spaceId: string; peerId: string; peerKey: string; revision: string | null; offset: number; maxBytes: number;
  catalogVersion?: 2; accessGeneration?: string;
};
export type ChangeRequest = {
  spaceId: string; peerId: string; peerKey: string; baseRevision: string; baseGeneration: string; maxBytes: number;
};
export type DragTargetRequest = {
  spaceId: string;
  peerId: string;
  peerKey: string;
  itemId?: string;
  targetKind?: 'card' | 'zone';
  targetId?: string;
  revision: string;
  zoneId?: string;
  zoneRevision?: string;
};
export type DragTargetInfo = {
  allowed: boolean;
  generation: string;
  expiresAtMs: number | null;
  version: string;
  targetKind?: 'card' | 'zone';
  targetId?: string;
  zoneId?: string | null;
};
export type DragOperationTargetsRequest = {
  spaceId: string;
  peerId: string;
  peerKey: string;
  operationJson: string;
};
export type DragOperationTargetsInfo = {
  generation: string;
  expiresAtMs: number | null;
  targets: DragTarget[];
};
export type OrganizerDragTargetRequest = {
  spaceId: string;
  targetKind: 'card' | 'zone';
  targetId: string;
  revision: string;
  zoneId?: string;
  zoneRevision?: string;
};
export type OrganizerDragTargetInfo = {
  allowed: boolean;
  organizerDeviceId: string;
  generation: string;
  expiresAtMs: number | null;
  targetKind: 'card' | 'zone';
  targetId: string;
  zoneId: string | null;
  version: string;
};
export type OrganizerDragCommitRequest = {
  spaceId: string;
  targetKind: 'card' | 'zone';
  targetId: string;
  expectedVersion: string;
  expectedGeneration: string;
  zoneId?: string;
  x: number;
  y: number;
};
export type HostDragEvent = {
  status: 'granted' | 'denied' | 'released' | 'preview';
  targetKind: 'card' | 'zone';
  targetId: string;
  zoneId?: string;
  peerId: string;
  token: string;
  point: { x: number; y: number } | null;
};
export type HostActiveDrag = {
  targetKind: 'card' | 'zone';
  targetId: string;
  zoneId?: string;
  peerId: string;
  token: string;
  preview: { x: number; y: number } | null;
};
export type HostDragDisplayPosition = {
  x: number;
  y: number;
  dragging: boolean;
  token: string | null;
  peerId: string | null;
};
export type OrganizerDragFinishResult = {
  status: 'applied' | 'conflict' | 'denied';
  revision?: string;
};
export type DragHostClock = {
  now(): number;
  schedule?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  cancel?: (id: ReturnType<typeof setTimeout>) => void;
};
export type SpaceFileStatusHostMetrics = {
  documentLoads: number;
  documentWrites: number;
  snapshotFramesSent: number;
  deltaFramesSent: number;
  bytesSent: number;
  maxSubscriberQueueFrames: number;
  maxSubscriberQueueBytes: number;
  subscriberQueueOverflows: number;
  acceptedReports: number;
  rejectedReports: number;
};

export type FileStatusBackendMetrics = {
  documentLoads: number;
  documentWrites: number;
  acceptedReports: number;
  rejectedReports: number;
};

export type FileStatusSyncResult = {
  accessGeneration: string;
  generationChanged: boolean;
  changedEntries: FileStatusPublicEntry[];
  removedItemIds: string[];
  snapshotEntries: FileStatusPublicEntry[];
  newOrganizerItemIds: string[];
  metrics: FileStatusBackendMetrics;
};

export type FileStatusSubscribeResult = {
  accessGeneration: string;
  checkSessionId: string;
  isNewOwnerSession: boolean;
  ownerChangedEntries: FileStatusPublicEntry[];
  snapshotEntries: FileStatusPublicEntry[];
  metrics: FileStatusBackendMetrics;
};

export type FileStatusDeltaResult = {
  accessGeneration: string;
  changedEntries: FileStatusPublicEntry[];
  removedItemIds: string[];
  metrics: FileStatusBackendMetrics;
};

export type FileStatusReverifyBeginResult = {
  batchId: string;
  accessGeneration: string;
  invalidatedEntries: FileStatusPublicEntry[];
  jobCount: number;
};

export type FileStatusPolicy = {
  hostSessionId?: string;
  openSession(request: { spaceId: string; hostSessionId: string }): Promise<FileStatusSyncResult>;
  closeSession(request: { spaceId: string; hostSessionId: string }): Promise<void>;
  syncCatalog(request: {
    spaceId: string;
    hostSessionId: string;
    forceGenerationReset?: boolean;
  }): Promise<FileStatusSyncResult>;
  subscribe(request: {
    spaceId: string;
    hostSessionId: string;
    peerId: string;
    peerKey: string;
    connectionBinding: string;
    accessGeneration: string;
  }): Promise<FileStatusSubscribeResult>;
  disconnectPeer(request: {
    spaceId: string;
    hostSessionId: string;
    peerId: string;
    connectionBinding: string;
  }): Promise<FileStatusDeltaResult>;
  report(request: {
    spaceId: string;
    hostSessionId: string;
    peerId: string;
    peerKey: string;
    connectionBinding: string;
    checkSessionId: string;
    accessGeneration: string;
    reports: FileStatusReportItem[];
  }): Promise<FileStatusDeltaResult>;
  invalidate(request: {
    spaceId: string;
    hostSessionId: string;
    peerId: string;
    peerKey: string;
    connectionBinding: string;
    checkSessionId: string;
    accessGeneration: string;
    items: FileStatusInvalidateItem[];
  }): Promise<FileStatusDeltaResult>;
  invalidateOrganizer(request: {
    spaceId: string;
    hostSessionId: string;
    itemId: string;
  }): Promise<FileStatusDeltaResult>;
  beginOrganizerReverify(request: {
    spaceId: string;
    hostSessionId: string;
    itemIds?: string[];
  }): Promise<FileStatusReverifyBeginResult>;
  runOrganizerReverify(request: {
    spaceId: string;
    hostSessionId: string;
    batchId: string;
  }): Promise<FileStatusDeltaResult>;
  onFileStatus?: (event: SpaceFileStatusEvent) => void;
};

type DirectScope = { spaceId: string; hostSessionId: string };
export type DirectHostPolicy = {
  organizer(): { organizerDeviceId: string; organizerPublicKeyB64: string; expiresAtMs: number | null } | undefined;
  owner(args: DirectScope & { itemId: string }): Promise<{ ownerId: string }>;
  issue(args: DirectScope & {
    requesterId: string; ownerId: string; requesterKey: string; ownerKey: string;
    itemId: string; contentVersion: string; transferId: string; accessGeneration: string;
  }): Promise<DirectGrant>;
  sign(args: DirectScope & { grant: DirectGrant; kind: string; payload: string; mid: string | null }): Promise<string>;
  onDownload?: (snapshot: DownloadSnapshot) => void;
  readChunk?(args: DirectScope & { grant: DirectGrant; peerDeviceId: string; offset: number }): Promise<Chunk>;
  redeem(args: DirectScope & { grant: DirectGrant; peerDeviceId: string }): Promise<void>;
};

function validControlId(value: unknown, limit = 128): value is string {
  return typeof value === 'string' && !!value.trim() && value !== '.' && value !== '..' &&
    !/[|/\\\x00-\x1f\x7f]/.test(value) && utf8Encode(value).length <= limit && utf8Decode(utf8Encode(value)) === value;
}

// Every inbound control or signal is a flat object. Count separators outside
// string values to reject duplicate keys collapsed by JSON.parse.
function readTransfer(data: ArrayBuffer): Record<string, unknown> | null {
  if (data.byteLength > 32768) return null;
  const text = utf8Decode(new Uint8Array(data));
  if (!text.includes('SPACE_TRANSFER_')) return null;
  const frame = JSON.parse(text);
  if (typeof frame?.type !== 'string' || !frame.type.startsWith('SPACE_TRANSFER_')) return null;
  if (frame.type !== 'SPACE_TRANSFER_SIGNAL' && data.byteLength > 8192) throw new Error('control too large');
  const fields = text.replace(/"(?:[^"\\]|\\.)*"/g, '').split(':').length - 1;
  if (fields !== Object.keys(frame).length) throw new Error('invalid control fields');
  return frame;
}

export type DragPolicy = {
  target(request: DragTargetRequest): Promise<DragTargetInfo>;
  operationTargets?: (request: DragOperationTargetsRequest) => Promise<DragOperationTargetsInfo>;
  organizerTarget?: (request: OrganizerDragTargetRequest) => Promise<OrganizerDragTargetInfo>;
  organizerCommit?: (request: OrganizerDragCommitRequest) => Promise<string>;
  onDrag?: (event: HostDragEvent) => void;
  initialDragToken?: number;
  onDragToken?: (token: number) => void;
  clock?: DragHostClock;
};

type MoveRequest = Pick<PageRequest, 'spaceId' | 'peerId' | 'peerKey'> & { operationJson: string };

export function isRevision(value: unknown): value is string {
  return typeof value === 'string' && /^(0|[1-9]\d{0,19})$/.test(value) &&
    BigInt(value) <= 18446744073709551615n;
}

const isOpId = (value: unknown): value is string =>
  typeof value === 'string' && value.trim().length > 0 &&
  !/[|\x00-\x1f\x7f]/.test(value) && utf8Encode(value).byteLength <= 128;

const relay = /\btyp\s+relay\b/i;

const isExtendedTarget = (target: DragTarget): boolean =>
  target.kind === 'zone' || target.parent !== '';

const isWorldCoord = (value: unknown): value is number =>
  typeof value === 'number' && Number.isFinite(value) && Math.abs(value) <= 1e7;

const normalizeZero = (value: number): number => (Object.is(value, -0) ? 0 : value);

function encodeDragEvent(
  status: 'granted' | 'denied' | 'released',
  target: DragTarget,
  peerId: string,
  token: number,
): Record<string, unknown> {
  if (target.kind === 'zone') {
    return {
      type: 'SPACE_DRAG_EVENT',
      status,
      target_kind: 'zone',
      target_id: target.id,
      peer_id: peerId,
      token: String(token),
    };
  }
  if (target.parent !== '') {
    return {
      type: 'SPACE_DRAG_EVENT',
      status,
      target_kind: 'card',
      target_id: target.id,
      zone_id: target.parent,
      peer_id: peerId,
      token: String(token),
    };
  }
  return {
    type: 'SPACE_DRAG_EVENT',
    status,
    item_id: target.id,
    peer_id: peerId,
    token: String(token),
  };
}

function extractTopLevelUint64(rawJson: string, key: string): string | null {
  let braceDepth = 0;
  let bracketDepth = 0;
  let inString = false;
  let escaped = false;
  let found: string | null = null;
  let count = 0;
  const target = JSON.stringify(key);
  for (let i = 0; i < rawJson.length; i++) {
    const ch = rawJson[i];
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      continue;
    }
    if (ch === '{') {
      braceDepth++;
    } else if (ch === '}') {
      braceDepth--;
    } else if (ch === '[') {
      bracketDepth++;
    } else if (ch === ']') {
      bracketDepth--;
    } else if (ch === '"') {
      if (braceDepth === 1 && bracketDepth === 0 && rawJson.startsWith(target, i)) {
        let j = i + target.length;
        while (j < rawJson.length && /\s/.test(rawJson[j])) j++;
        if (rawJson[j] === ':') {
          j++;
          while (j < rawJson.length && /\s/.test(rawJson[j])) j++;
          const m = /^(0|[1-9]\d{0,19})(?=[,\s}])/.exec(rawJson.slice(j));
          count++;
          if (!m || !isRevision(m[1]) || count > 1) return null;
          found = m[1];
          i = j + m[1].length - 1;
          continue;
        }
      }
      inString = true;
    }
  }
  return count === 1 ? found : null;
}

function parseZoneCommandDragSpec(
  rawOperation: string,
  op: Record<string, unknown>,
  spaceId: string,
  peerId: string,
): { accessGeneration: string; spec: { target: DragTarget; version: string; x: number; y: number } } | null {
  if (op.space_id !== spaceId || op.author_device_id !== peerId || typeof op.payload_json !== 'string') {
    return null;
  }
  const accessGeneration = extractTopLevelUint64(rawOperation, 'access_generation');
  const baseItemRev = extractTopLevelUint64(rawOperation, 'base_item_revision');
  if (!accessGeneration || !baseItemRev) return null;
  let payload: Record<string, unknown>;
  try {
    const parsed = JSON.parse(op.payload_json);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    payload = parsed as Record<string, unknown>;
  } catch {
    return null;
  }
  if (op.action === 'move_zone') {
    if (op.target_item_id !== null && op.target_item_id !== undefined) return null;
    if (!isOpId(payload.zone_id)) return null;
    const baseZoneRev = extractTopLevelUint64(op.payload_json, 'base_zone_revision');
    if (!baseZoneRev || baseZoneRev === '0' || baseItemRev !== baseZoneRev) return null;
    const origin = payload.world_origin as Record<string, unknown> | undefined;
    if (!origin || typeof origin !== 'object' || Array.isArray(origin)) return null;
    if (!isWorldCoord(origin.x) || !isWorldCoord(origin.y)) return null;
    return {
      accessGeneration,
      spec: {
        target: { kind: 'zone', id: payload.zone_id, parent: '' },
        version: baseZoneRev,
        x: normalizeZero(origin.x),
        y: normalizeZero(origin.y),
      },
    };
  }
  if (op.action === 'move_canvas_item') {
    if (!isOpId(op.target_item_id)) return null;
    const origin = payload.target_world_origin as Record<string, unknown> | undefined;
    if (!origin || typeof origin !== 'object' || Array.isArray(origin)) return null;
    if (!isWorldCoord(origin.x) || !isWorldCoord(origin.y)) return null;
    const hasExpectedZone = payload.expected_zone_id !== null && payload.expected_zone_id !== undefined;
    const hasBaseZoneRev = payload.base_zone_revision !== null && payload.base_zone_revision !== undefined;
    if (hasExpectedZone !== hasBaseZoneRev) return null;
    if (hasExpectedZone) {
      if (!isOpId(payload.expected_zone_id)) return null;
      const baseZoneRev = extractTopLevelUint64(op.payload_json, 'base_zone_revision');
      if (!baseZoneRev || baseZoneRev === '0') return null;
      return {
        accessGeneration,
        spec: {
          target: { kind: 'card', id: op.target_item_id, parent: payload.expected_zone_id },
          version: `${baseItemRev}:${baseZoneRev}`,
          x: normalizeZero(origin.x),
          y: normalizeZero(origin.y),
        },
      };
    }
    return {
      accessGeneration,
      spec: {
        target: { kind: 'card', id: op.target_item_id, parent: '' },
        version: baseItemRev,
        x: normalizeZero(origin.x),
        y: normalizeZero(origin.y),
      },
    };
  }
  return null;
}

// Receives only events from startSpaceHost, which verifies signed answers against the join challenge.
export function hostCatalogChannels(
  spaceId: string, signal: Signal, page: (request: PageRequest) => Promise<string>,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
  move?: (request: MoveRequest) => Promise<string>,
  onCatalogChanged?: (revision: string) => void,
  zone?: (request: MoveRequest) => Promise<string>,
  change?: (request: ChangeRequest) => Promise<string>,
  cursorPolicy?: CursorPolicy,
  dragPolicy?: DragPolicy,
  fileStatusPolicy?: FileStatusPolicy,
  directPolicy?: DirectHostPolicy,
) {
  const cursors = createSpaceCursorHost(spaceId, cursorPolicy);
  const dragEnabled = Boolean(dragPolicy && cursorPolicy && move);
  const zoneDragEnabled = Boolean(dragEnabled && zone && dragPolicy?.operationTargets);
  const organizerDragEnabled = Boolean(dragPolicy?.organizerTarget && dragPolicy?.organizerCommit);
  const fileStatusEnabled = Boolean(fileStatusPolicy);
  const hostSessionId = fileStatusPolicy?.hostSessionId ??
    (typeof crypto?.randomUUID === 'function'
      ? `fs-host-${crypto.randomUUID()}`
      : `fs-host-${Date.now()}-${Math.random().toString(16).slice(2)}`);
  const dragHost = createDragHost(dragPolicy?.initialDragToken ?? 0);
  const dragClockNow = dragPolicy?.clock?.now ?? (() => performance.now());
  const dragSchedule = dragPolicy?.clock?.schedule ?? ((fn: () => void, ms: number) => setTimeout(fn, ms));
  const dragCancel = dragPolicy?.clock?.cancel ?? ((id: ReturnType<typeof setTimeout>) => clearTimeout(id));
  const channels = new Map<string, Channel>();
  const bindingPeers = new Map<string, string>();
  let connectionSeq = 0;
  const organizerBinding = `local-organizer:${++connectionSeq}`;
  let organizerDeviceId: string | undefined;
  let organizerLastPreview: bigint | undefined;
  let organizerDragGeneration: string | undefined;
  let activeDragGeneration: bigint | undefined;
  let dragRoomExpiry: bigint | undefined;
  let lastDragNow = 0n;
  let dragTimer: ReturnType<typeof setTimeout> | undefined;
  let dragTimerDeadline: bigint | undefined;
  let mutationChain = Promise.resolve();
  let fileStatusMutationChain = Promise.resolve();
  let fileStatusOpened = false;
  let fileStatusGeneration: string | undefined;
  let fileStatusSeq = 0n;
  let fileStatusNextSnapshotId = 0n;
  const lastPublicFileStatuses = new Map<string, FileStatusPublicEntry>();
  const fileStatusMetricsState: SpaceFileStatusHostMetrics = {
    documentLoads: 0,
    documentWrites: 0,
    snapshotFramesSent: 0,
    deltaFramesSent: 0,
    bytesSent: 0,
    maxSubscriberQueueFrames: 0,
    maxSubscriberQueueBytes: 0,
    subscriberQueueOverflows: 0,
    acceptedReports: 0,
    rejectedReports: 0,
  };
  let iceServers: RTCIceServer[] | undefined;

  function emitFileStatusEvent(event: SpaceFileStatusEvent) {
    if (!fileStatusPolicy?.onFileStatus) return;
    try { fileStatusPolicy.onFileStatus(event); } catch { /* isolate optional UI consumers */ }
  }

  function applyBackendMetrics(metrics?: FileStatusBackendMetrics) {
    if (!metrics) return;
    if (Number.isFinite(metrics.documentLoads)) fileStatusMetricsState.documentLoads = metrics.documentLoads;
    if (Number.isFinite(metrics.documentWrites)) fileStatusMetricsState.documentWrites = metrics.documentWrites;
    if (Number.isFinite(metrics.acceptedReports)) fileStatusMetricsState.acceptedReports = metrics.acceptedReports;
    if (Number.isFinite(metrics.rejectedReports)) fileStatusMetricsState.rejectedReports = metrics.rejectedReports;
  }

  function enqueueFileStatusMutation(fn: () => Promise<void>): Promise<void> {
    const task = fileStatusMutationChain.then(fn, fn);
    fileStatusMutationChain = task.then(() => {}, () => {});
    return task;
  }

  // Only the native store resolves ownership and issues grants. Never trust a peer-supplied owner.
  type Slot = {
    grant: DirectGrant; requester: Channel | undefined; owner: Channel | undefined;
    requesterKey: string; ownerKey: string; expiry?: ReturnType<typeof setTimeout>;
    renewal?: ReturnType<typeof setTimeout>; grace?: ReturnType<typeof setTimeout>;
    link?: ReturnType<typeof createDirectLink>; direct: boolean; ready: boolean;
    offered: boolean; answered: boolean; candidates: number;
  };
  const transfers = new Map<string, Slot>();
  const sessionBusy = trackSpaceActivity();
  const downloads = createFileDownloads({
    status: fileStatus, request: requestTransfer, cancel: cancelTransfer, onChange: directPolicy?.onDownload,
    existing: key => transfers.get(key)?.ready ? transfers.get(key)?.link?.pull : undefined,
  });
  const pendingTransfers = new Map<string, { requester: string; item: string; result: Promise<string | null> }>();
  function sendTransfer(peer: string, frame: object): boolean {
    const channel = channels.get(peer);
    if (closed || !channel?.transferSubscribed || channel.dc.readyState !== 'open') return false;
    const bytes = utf8Encode(JSON.stringify(frame));
    if (bytes.byteLength > channel.fileStatusMaxFrameBytes || channel.dc.bufferedAmount + bytes.byteLength > 524288) return false;
    try { channel.dc.send(bytes); return true; } catch { return false; }
  }
  function sendEnd(peer: string, id: string, reason: string) {
    if (peer !== directPolicy?.organizer()?.organizerDeviceId && !closed && channels.has(peer) &&
        !sendTransfer(peer, { type: 'SPACE_TRANSFER_ENDED', transfer_control_version: 1, transfer_id: id, reason })) {
      remove(peer);
    }
  }
  function disposeSlot(slot: Slot) {
    clearTimeout(slot.expiry);
    clearTimeout(slot.renewal);
    clearTimeout(slot.grace);
    slot.link?.close();
  }
  function retire(slot: Slot, reason: string) {
    const g = slot.grant;
    if (transfers.get(g.transfer_id) !== slot) return;
    transfers.delete(g.transfer_id);
    sessionBusy(transfers.size > 0);
    downloads.disconnect(g.transfer_id, reason);
    disposeSlot(slot);
    for (const peer of [g.requester_device_id, g.owner_device_id]) sendEnd(peer, g.transfer_id, reason);
  }
  function channelCurrent(peer: string, channel: Channel | undefined, generation: string) {
    if (peer === directPolicy?.organizer()?.organizerDeviceId) return !channel;
    return !!channel && channels.get(peer) === channel && channel.transferSubscribed &&
      channel.dc.readyState === 'open' && channel.fileStatusGeneration === generation;
  }
  function liveSlot(slot: Slot) {
    const g = slot.grant;
    const status = fileStatus(g.item_id);
    return !closed && transfers.get(g.transfer_id) === slot &&
      status?.isOriginalVerified && status.contentVersion === g.content_version &&
      g.access_generation === fileStatusGeneration && Date.now() >= Number(g.issued_at_ms) &&
      Date.now() < Number(g.expires_at_ms) &&
      channelCurrent(g.requester_device_id, slot.requester, g.access_generation) &&
      channelCurrent(g.owner_device_id, slot.owner, g.access_generation);
  }
  function revalidateTransfers() {
    for (const slot of [...transfers.values()]) if (!liveSlot(slot)) retire(slot, 'unavailable');
  }
  async function routeSignal(slot: Slot, sender: string, signal: DirectSignal): Promise<boolean> {
    const g = slot.grant;
    if (!slot.direct || !liveSlot(slot) || signal.grant_id !== g.grant_id ||
        (sender !== g.requester_device_id && sender !== g.owner_device_id)) return false;
    const requester = sender === g.requester_device_id;
    try {
      await verifyDirectSignal(signal, g, sender, requester ? slot.requesterKey : slot.ownerKey);
    } catch { return false; }
    if (!liveSlot(slot)) return false;
    switch (signal.kind) {
      case 'offer':
        if (slot.offered) return false;
        slot.offered = true; break;
      case 'answer':
        if (!slot.offered || slot.answered) return false;
        slot.answered = true; break;
      case 'ice':
        if (++slot.candidates > 128) return false;
        break;
    }
    const target = requester ? g.owner_device_id : g.requester_device_id;
    if (target === g.organizer_device_id) {
      slot.link?.receive(signal);
    } else if (!sendTransfer(target, signal)) {
      retire(slot, 'disconnected');
      return false;
    }
    return true;
  }
  function renewalAt(g: DirectGrant) {
    const expires = Number(g.expires_at_ms);
    const lifetime = expires - Number(g.issued_at_ms);
    return expires - Math.min(20_000, Math.max(Math.floor(lifetime / 5), Math.min(2000, Math.floor(lifetime / 2))));
  }
  async function renew(slot: Slot) {
    const g = slot.grant;
    if (!liveSlot(slot) || !slot.direct || (slot.link ? !slot.ready : !slot.answered) ||
        Date.now() < renewalAt(g)) return;
    const result = await beginTransfer(g.requester_device_id, g.transfer_id, g.item_id, g.content_version, slot);
    if (!result) retire(slot, 'denied');
  }
  function startOrganizerLink(slot: Slot, peer: string, key: string) {
    const g = slot.grant;
    const local = g.organizer_device_id;
    const policy = directPolicy!;
    const scope = { spaceId, hostSessionId, grant: g };
    const ready = async () => {
      if (!liveSlot(slot) || slot.ready) return;
      if (local === g.owner_device_id) await policy.redeem({ ...scope, peerDeviceId: peer });
      if (!liveSlot(slot) || slot.grace) return;
      slot.ready = true;
      if (local === g.requester_device_id) {
        downloads.ready(g.transfer_id, slot.link!.pull);
        slot.renewal = setTimeout(() => void renew(slot), Math.max(0, renewalAt(g) - Date.now()));
      }
    };
    slot.link = createDirectLink({
      grant: g, selfId: local, peerPublicKeyB64: key, iceServers: iceServers!, createPeer,
      sign: async bytes => {
        const [domain, signature, sender, kind, payload, mid] = JSON.parse(utf8Decode(bytes));
        if (!liveSlot(slot) || domain !== 'dd-space-direct-v1' || signature !== g.signature_b64 ||
            sender !== local) throw new Error('stale direct link');
        const signed = await policy.sign({ ...scope, kind, payload, mid: mid || null });
        if (!liveSlot(slot)) throw new Error('stale direct link');
        return signed;
      },
      send: frame => routeSignal(slot, local, frame),
      onReady: ready,
      async onBlock(parts) {
        if (!liveSlot(slot) || !slot.ready) throw new Error('Inactive transfer');
        await downloads.receive(g.transfer_id, parts);
      },
      async readChunk(offset) {
        if (!liveSlot(slot) || !slot.ready || !policy.readChunk) throw new Error('Inactive transfer');
        const data = await policy.readChunk({ ...scope, peerDeviceId: peer, offset });
        if (!liveSlot(slot)) throw new Error('Inactive transfer');
        return data;
      },
      onFail: () => {
        if (slot.ready && liveSlot(slot) && Date.now() >= renewalAt(g) - 1000) {
          slot.ready = false;
          slot.grace = setTimeout(() => retire(slot, 'disconnected'), 1000);
        } else retire(slot, 'disconnected');
      },
    });
    slot.link.start();
  }
  function installTransfer(slot: Slot, previous?: Slot) {
    const g = slot.grant;
    const parties = [g.owner_device_id, g.requester_device_id];
    if (previous) disposeSlot(previous);
    transfers.set(g.transfer_id, slot);
    sessionBusy(true);
    slot.expiry = setTimeout(() => retire(slot, 'expired'), Math.max(0, Number(g.expires_at_ms) - Date.now()));
    try {
      for (const party of parties) {
        if (party === g.organizer_device_id) continue;
        if (!sendTransfer(party, { type: 'SPACE_TRANSFER_GRANT', transfer_control_version: 1, grant: g,
          peer_public_key_b64: party === g.owner_device_id ? slot.requesterKey : slot.ownerKey })) {
          retire(slot, 'disconnected');
          return false;
        }
      }
      if (slot.direct) {
        for (const party of parties) {
          const peer = party === g.owner_device_id ? g.requester_device_id : g.owner_device_id;
          if (party === g.organizer_device_id) {
            startOrganizerLink(slot, peer, party === g.owner_device_id ? slot.requesterKey : slot.ownerKey);
          } else if (!sendTransfer(party, { type: 'SPACE_TRANSFER_CONNECT', transfer_control_version: 1,
            transfer_id: g.transfer_id, grant_id: g.grant_id, peer_device_id: peer })) {
            retire(slot, 'disconnected');
            return false;
          }
        }
      }
      return true;
    } catch { retire(slot, 'disconnected'); return false; }
  }
  function beginTransfer(requesterId: string, transferId: string, itemId: string, contentVersion: string, previous?: Slot) {
    const policy = directPolicy;
    const org = policy?.organizer();
    const generation = fileStatusGeneration;
    const requester = channels.get(requesterId);
    const requestKey = requester?.peerKey ?? org?.organizerPublicKeyB64;
    const initial = lastPublicFileStatuses.get(itemId);
    if (!org || !policy || !generation || !requestKey || !initial || !fileStatus(itemId)?.isOriginalVerified ||
        initial.content_version !== contentVersion || pendingTransfers.has(transferId) || pendingTransfers.size >= 16 ||
        !channelCurrent(requesterId, requester, generation)) return Promise.resolve(null);
    const pending = { requester: requesterId, item: itemId, result: Promise.resolve<string | null>(null) };
    pendingTransfers.set(transferId, pending);
    const issue = async () => {
      const { ownerId } = await policy.owner({ spaceId, hostSessionId, itemId });
      const owner = channels.get(ownerId);
      const ownerKey = owner?.peerKey ?? org.organizerPublicKeyB64;
      const current = () => {
        if (closed || !ownerId || requesterId === ownerId || !ownerKey || fileStatusGeneration !== generation ||
            pendingTransfers.get(transferId) !== pending || lastPublicFileStatuses.get(itemId) !== initial ||
            !channelCurrent(requesterId, requester, generation) || !channelCurrent(ownerId, owner, generation) ||
            transfers.get(transferId) !== previous) return false;
        if (previous) return liveSlot(previous) && previous.grant.owner_device_id === ownerId &&
          previous.requesterKey === requestKey && previous.ownerKey === ownerKey;
        if (transfers.size >= 6) return false;
        let owners = 0, requesters = 0;
        for (const { grant: g } of transfers.values()) {
          if (g.item_id === itemId && g.requester_device_id === requesterId) return false;
          if ([g.owner_device_id, g.requester_device_id].includes(ownerId)) owners++;
          if ([g.owner_device_id, g.requester_device_id].includes(requesterId)) requesters++;
        }
        return owners < 2 && requesters < 2;
      };
      if (!current()) return null;
      const grant = Object.freeze({ ...await policy.issue({ spaceId, hostSessionId, requesterId,
        ownerId, requesterKey: requestKey, ownerKey, itemId, contentVersion, transferId, accessGeneration: generation }) });
      if (!current()) return null;
      await verifyGrant(grant, org.organizerPublicKeyB64);
      if (!current() || grant.space_id !== spaceId || grant.access_generation !== generation ||
          grant.organizer_device_id !== org.organizerDeviceId || grant.requester_device_id !== requesterId ||
          grant.owner_device_id !== ownerId || grant.item_id !== itemId || grant.content_version !== contentVersion ||
          grant.transfer_id !== transferId || grant.grant_id === previous?.grant.grant_id ||
          Date.now() < Number(grant.issued_at_ms) || Date.now() >= Number(grant.expires_at_ms) ||
          (org.expiresAtMs != null && Number(grant.expires_at_ms) > org.expiresAtMs) ||
          (previous && Number(grant.expires_at_ms) <= Number(previous.grant.expires_at_ms))) return null;
      const direct = (!owner || owner.directSubscribed === true) && (!requester || requester.directSubscribed === true);
      const slot: Slot = { grant, owner, requester, ownerKey, requesterKey: requestKey, direct,
        ready: false, offered: false, answered: false, candidates: 0 };
      return installTransfer(slot, previous) ? transferId : null;
    };
    pending.result = issue().catch(() => null).finally(() => {
      if (pendingTransfers.get(transferId) === pending) pendingTransfers.delete(transferId);
    });
    return pending.result;
  }
  function requestTransfer(itemId: string): Promise<string | null> {
    revalidateTransfers();
    const self = directPolicy?.organizer()?.organizerDeviceId;
    const live = fileStatus(itemId);
    if (!self || !live?.isOriginalVerified) return Promise.resolve(null);
    for (const { grant: g } of transfers.values()) {
      if (g.requester_device_id === self && g.item_id === itemId) return Promise.resolve(g.transfer_id);
    }
    for (const pending of pendingTransfers.values()) {
      if (pending.requester === self && pending.item === itemId) return pending.result;
    }
    return beginTransfer(self, 'xfer-' + crypto.randomUUID(), itemId, live.contentVersion);
  }
  function cancelTransfer(id: string) {
    pendingTransfers.delete(id);
    const slot = transfers.get(id);
    if (slot) retire(slot, 'cancelled');
  }
  function activeTransferGrants() {
    revalidateTransfers();
    return [...transfers.values()].map(slot => slot.grant);
  }
  function readyTransferIds() {
    revalidateTransfers();
    return [...transfers.values()].filter(slot => slot.ready).map(slot => slot.grant.transfer_id);
  }
  async function processTransfer(sender: string, ch: Channel, frame: Record<string, unknown>) {
    if (closed || channels.get(sender) !== ch || !ch.transferSupported || !ch.fileStatusSubscribed ||
        ch.fileStatusGeneration !== fileStatusGeneration) return;
    if (validateDirectSignal(frame)) {
      const slot = transfers.get(frame.transfer_id);
      if (slot) await routeSignal(slot, sender, frame);
      return;
    }
    if (frame.transfer_control_version !== 1) return;
    const count = Object.keys(frame).length;
    if (count === 2 && ch.completed && ch.sentGeneration === fileStatusGeneration) {
      if (frame.type === 'SPACE_TRANSFER_SUBSCRIBE') ch.transferSubscribed = true;
      if (frame.type === 'SPACE_TRANSFER_DIRECT_SUBSCRIBE' && ch.transferSubscribed && ch.directSupported) {
        ch.directSubscribed = true;
      }
      return;
    }
    const id = frame.transfer_id;
    if (!ch.transferSubscribed || !validControlId(id)) return;
    const slot = transfers.get(id);
    if (frame.type === 'SPACE_TRANSFER_CANCEL' && count === 3) {
      if (slot && (slot.requester === ch || slot.owner === ch)) retire(slot, 'cancelled');
      if (pendingTransfers.get(id)?.requester === sender) pendingTransfers.delete(id);
    } else if (frame.type === 'SPACE_TRANSFER_RENEW' && count === 4 && slot?.requester === ch &&
               slot.grant.grant_id === frame.grant_id) {
      await renew(slot);
    } else if (frame.type === 'SPACE_TRANSFER_REQUEST' && count === 5 &&
               validControlId(frame.item_id) && validControlId(frame.content_version, 256)) {
      if (slot?.requester === ch) return;
      if (!await beginTransfer(sender, id, frame.item_id, frame.content_version) &&
          channels.get(sender) === ch) sendEnd(sender, id, 'denied');
    }
  }

  function resetSubscriberFileStatus(ch: Channel) {
    ch.transferSubscribed = false;
    ch.directSubscribed = false;
    ch.fileStatusSubscribed = false;
    ch.fileStatusCheckSessionId = undefined;
    ch.fileStatusGeneration = undefined;
    ch.fileStatusPendingSnapshot = undefined;
    ch.fileStatusQueue.length = 0;
    ch.fileStatusQueueHead = 0;
    ch.fileStatusQueueBytes = 0;
    ch.fileStatusNeedsResync = false;
  }

  function broadcastFileStatusDelta(
    accessGeneration: string,
    changedEntries: FileStatusPublicEntry[],
    removedItemIds: string[],
    excludingSubscriberId?: string,
  ) {
    if (closed || (changedEntries.length === 0 && removedItemIds.length === 0)) return;
    const validChanged = changedEntries.filter(isValidPublicEntry);
    if (validChanged.length === 0 && removedItemIds.length === 0) return;

    for (const entry of validChanged) {
      lastPublicFileStatuses.set(entry.item_id, entry);
    }
    for (const id of removedItemIds) {
      lastPublicFileStatuses.delete(id);
    }

    revalidateTransfers();
    let targetLimit: number = FILE_STATUS_LIMITS.maxFrameBytes;
    const subscriberIds = [...channels.keys()];
    for (const id of subscriberIds) {
      if (id === excludingSubscriberId) continue;
      const ch = channels.get(id);
      if (!ch || !ch.completed || !ch.fileStatusSubscribed || ch.fileStatusGeneration !== accessGeneration) {
        continue;
      }
      targetLimit = Math.min(targetLimit, Math.max(512, ch.fileStatusMaxFrameBytes));
    }

    const built = buildDeltaFrames({
      spaceId,
      accessGeneration,
      startSeq: fileStatusSeq.toString(),
      entries: validChanged,
      removedItemIds,
      maxFrameBytes: targetLimit,
    });
    if (!built) return;
    fileStatusSeq = BigInt(built.endSeq);

    const liveChanged: SpaceLiveFileStatus[] = [];
    for (const entry of validChanged) {
      const live = toLiveFileStatus(entry);
      if (live) liveChanged.push(live);
    }
    emitFileStatusEvent({
      type: 'updated',
      changed: liveChanged,
      removedItemIds: removedItemIds.slice(),
      accessGeneration,
      statusSeq: built.endSeq,
    });

    if (built.frames.length === 0) return;
    const failed: Array<{ id: string; binding: string }> = [];
    for (const id of subscriberIds) {
      if (id === excludingSubscriberId) continue;
      const ch = channels.get(id);
      if (!ch || !ch.completed || !ch.fileStatusSubscribed || ch.fileStatusGeneration !== accessGeneration) {
        continue;
      }
      if (!enqueueFileStatusDeltas(id, ch, built.frames)) {
        failed.push({ id, binding: ch.binding });
      }
    }
    for (const { id, binding } of failed) {
      if (channels.get(id)?.binding === binding) remove(id);
    }
  }

  function startFileStatusSnapshot(id: string, ch: Channel, accessGeneration: string) {
    if (closed || channels.get(id) !== ch || !ch.fileStatusSubscribed) return;
    const sortedIds = [...lastPublicFileStatuses.keys()].sort();
    const entries: FileStatusPublicEntry[] = [];
    for (const itemId of sortedIds) {
      const entry = lastPublicFileStatuses.get(itemId);
      if (entry) entries.push(entry);
    }
    fileStatusNextSnapshotId += 1n;
    const snapshotId = fileStatusNextSnapshotId;
    const statusSeq = fileStatusSeq.toString();
    const ranges = computeSnapshotPageRanges({
      spaceId,
      accessGeneration,
      snapshotId: snapshotId.toString(),
      statusSeq,
      entries,
      maxFrameBytes: ch.fileStatusMaxFrameBytes,
    });
    if (!ranges) return;
    ch.fileStatusNeedsResync = false;
    ch.fileStatusQueue.length = 0;
    ch.fileStatusQueueHead = 0;
    ch.fileStatusQueueBytes = 0;
    ch.fileStatusPendingSnapshot = {
      snapshotId,
      statusSeq,
      accessGeneration,
      entries,
      pageRanges: ranges,
      nextPageIndex: 0,
    };
    pumpFileStatusSubscriber(id, ch.binding);
  }

  function setChannelLowThreshold(dc: RTCDataChannel, bytes: number) {
    try {
      if ('bufferedAmountLowThreshold' in dc) {
        dc.bufferedAmountLowThreshold = bytes;
      }
    } catch {}
  }

  function enqueueFileStatusDeltas(
    id: string,
    ch: Channel,
    frames: Array<Uint8Array<ArrayBuffer>>,
  ): boolean {
    if (!ch.fileStatusSubscribed || ch.fileStatusNeedsResync) return true;
    const highWater = FILE_STATUS_LIMITS.transportHighWaterBytes;
    const maxFrames = FILE_STATUS_LIMITS.maxSubscriberQueueFrames;
    const maxBytes = FILE_STATUS_LIMITS.maxSubscriberQueueBytes;

    for (const frame of frames) {
      const queueEmpty = ch.fileStatusQueueHead >= ch.fileStatusQueue.length;
      if (!ch.fileStatusPendingSnapshot && queueEmpty && ch.dc.bufferedAmount + frame.byteLength <= highWater) {
        if (ch.dc.readyState !== 'open') return false;
        try {
          ch.dc.send(frame);
          fileStatusMetricsState.deltaFramesSent += 1;
          fileStatusMetricsState.bytesSent += frame.byteLength;
        } catch {
          return false;
        }
        continue;
      }
      const queuedCount = ch.fileStatusQueue.length - ch.fileStatusQueueHead;
      if (queuedCount + 1 > maxFrames || ch.fileStatusQueueBytes + frame.byteLength > maxBytes) {
        ch.fileStatusPendingSnapshot = undefined;
        ch.fileStatusQueue.length = 0;
        ch.fileStatusQueueHead = 0;
        ch.fileStatusQueueBytes = 0;
        ch.fileStatusNeedsResync = true;
        fileStatusMetricsState.subscriberQueueOverflows += 1;
        setChannelLowThreshold(ch.dc, highWater / 2);
        return true;
      }
      ch.fileStatusQueue.push(frame);
      ch.fileStatusQueueBytes += frame.byteLength;
      const newCount = ch.fileStatusQueue.length - ch.fileStatusQueueHead;
      if (newCount > fileStatusMetricsState.maxSubscriberQueueFrames) {
        fileStatusMetricsState.maxSubscriberQueueFrames = newCount;
      }
      if (ch.fileStatusQueueBytes > fileStatusMetricsState.maxSubscriberQueueBytes) {
        fileStatusMetricsState.maxSubscriberQueueBytes = ch.fileStatusQueueBytes;
      }
      setChannelLowThreshold(ch.dc, highWater / 2);
    }
    pumpFileStatusSubscriber(id, ch.binding);
    return true;
  }

  function pumpFileStatusSubscriber(id: string, binding: string) {
    const ch = channels.get(id);
    if (closed || !ch || ch.binding !== binding || !ch.fileStatusSubscribed) return;
    if (ch.dc.readyState !== 'open') return;
    const highWater = FILE_STATUS_LIMITS.transportHighWaterBytes;

    if (ch.fileStatusNeedsResync) {
      if (ch.dc.bufferedAmount <= highWater / 2 && ch.fileStatusGeneration) {
        startFileStatusSnapshot(id, ch, ch.fileStatusGeneration);
      } else {
        setChannelLowThreshold(ch.dc, highWater / 2);
      }
      return;
    }

    while (ch.fileStatusPendingSnapshot &&
           ch.fileStatusPendingSnapshot.nextPageIndex < ch.fileStatusPendingSnapshot.pageRanges.length) {
      const snap = ch.fileStatusPendingSnapshot;
      const range = snap.pageRanges[snap.nextPageIndex];
      const slice = snap.entries.slice(range.start, range.end);
      const data = encodeSnapshotFrame({
        space_id: spaceId,
        access_generation: snap.accessGeneration,
        snapshot_id: snap.snapshotId.toString(),
        status_seq: snap.statusSeq,
        page_index: snap.nextPageIndex,
        total_pages: snap.pageRanges.length,
        entries: slice,
      }, ch.fileStatusMaxFrameBytes);
      if (!data) {
        ch.fileStatusPendingSnapshot = undefined;
        ch.fileStatusNeedsResync = true;
        return;
      }
      if (snap.nextPageIndex > 0 && ch.dc.bufferedAmount + data.byteLength > highWater) {
        setChannelLowThreshold(ch.dc, highWater / 2);
        return;
      }
      try {
        ch.dc.send(data);
        fileStatusMetricsState.snapshotFramesSent += 1;
        fileStatusMetricsState.bytesSent += data.byteLength;
      } catch {
        if (channels.get(id)?.binding === binding) remove(id);
        return;
      }
      snap.nextPageIndex += 1;
      if (snap.nextPageIndex >= snap.pageRanges.length) {
        ch.fileStatusPendingSnapshot = undefined;
      }
    }

    while (ch.fileStatusQueueHead < ch.fileStatusQueue.length) {
      const frame = ch.fileStatusQueue[ch.fileStatusQueueHead];
      if (ch.dc.bufferedAmount + frame.byteLength > highWater) {
        setChannelLowThreshold(ch.dc, highWater / 2);
        break;
      }
      try {
        ch.dc.send(frame);
        fileStatusMetricsState.deltaFramesSent += 1;
        fileStatusMetricsState.bytesSent += frame.byteLength;
      } catch {
        if (channels.get(id)?.binding === binding) remove(id);
        return;
      }
      ch.fileStatusQueueHead += 1;
      ch.fileStatusQueueBytes -= frame.byteLength;
    }
    if (ch.fileStatusQueueHead >= ch.fileStatusQueue.length) {
      ch.fileStatusQueue.length = 0;
      ch.fileStatusQueueHead = 0;
      ch.fileStatusQueueBytes = 0;
    } else if (ch.fileStatusQueueHead >= 32) {
      ch.fileStatusQueue.splice(0, ch.fileStatusQueueHead);
      ch.fileStatusQueueHead = 0;
    }
  }

  function applyFileStatusSyncResult(result: FileStatusSyncResult) {
    if (closed) return;
    applyBackendMetrics(result.metrics);
    if (result.generationChanged || fileStatusGeneration === undefined || fileStatusGeneration !== result.accessGeneration) {
      const genChanged = fileStatusGeneration !== undefined && fileStatusGeneration !== result.accessGeneration;
      fileStatusGeneration = result.accessGeneration;
      if (genChanged || result.generationChanged) {
        for (const ch of channels.values()) {
          resetSubscriberFileStatus(ch);
        }
      }
      lastPublicFileStatuses.clear();
      revalidateTransfers();
      const liveMap: Record<string, SpaceLiveFileStatus> = Object.create(null);
      for (const entry of result.snapshotEntries) {
        if (!isValidPublicEntry(entry)) continue;
        lastPublicFileStatuses.set(entry.item_id, entry);
        const live = toLiveFileStatus(entry);
        if (live) liveMap[live.itemId] = live;
      }
      emitFileStatusEvent({
        type: 'snapshot',
        statuses: liveMap,
        accessGeneration: result.accessGeneration,
        statusSeq: fileStatusSeq.toString(),
      });
    } else if (result.changedEntries.length > 0 || result.removedItemIds.length > 0) {
      broadcastFileStatusDelta(
        result.accessGeneration,
        result.changedEntries,
        result.removedItemIds,
      );
    }
  }

  function runOrganizerReverifyInternal(itemIds?: string[]): Promise<void> {
    if (!fileStatusEnabled || closed) return Promise.resolve();
    return enqueueFileStatusMutation(async () => {
      if (closed || !fileStatusPolicy) return;
      if (!fileStatusOpened) {
        try {
          const opened = await fileStatusPolicy.openSession({ spaceId, hostSessionId });
          if (closed) return;
          fileStatusOpened = true;
          applyFileStatusSyncResult(opened);
        } catch {
          return;
        }
      }
      let begin: FileStatusReverifyBeginResult;
      try {
        begin = await fileStatusPolicy.beginOrganizerReverify({
          spaceId,
          hostSessionId,
          ...(itemIds !== undefined ? { itemIds } : {}),
        });
      } catch {
        return;
      }
      if (closed) return;
      if (begin.invalidatedEntries.length > 0) {
        broadcastFileStatusDelta(begin.accessGeneration, begin.invalidatedEntries, []);
      }
      if (begin.jobCount === 0) return;
      // Release mutation queue while off-thread SHA-256 runs? Keep batch order serialized on commit.
      const runPromise = fileStatusPolicy.runOrganizerReverify({
        spaceId,
        hostSessionId,
        batchId: begin.batchId,
      });
      void runPromise.then(delta => {
        if (closed) return;
        void enqueueFileStatusMutation(async () => {
          if (closed) return;
          applyBackendMetrics(delta.metrics);
          if (delta.changedEntries.length > 0 || delta.removedItemIds.length > 0) {
            broadcastFileStatusDelta(
              delta.accessGeneration,
              delta.changedEntries,
              delta.removedItemIds,
            );
          }
        });
      }).catch(() => {});
    });
  }

  function reverifyOrganizerFiles(itemIds?: string[]): Promise<void> {
    if (!fileStatusEnabled || closed) return Promise.resolve();
    return enqueueFileStatusMutation(async () => {
      if (closed || !fileStatusPolicy) return;
      if (!fileStatusOpened) {
        try {
          const opened = await fileStatusPolicy.openSession({ spaceId, hostSessionId });
          if (closed) return;
          fileStatusOpened = true;
          applyFileStatusSyncResult(opened);
        } catch {
          return;
        }
      }
      let begin: FileStatusReverifyBeginResult;
      try {
        begin = await fileStatusPolicy.beginOrganizerReverify({
          spaceId,
          hostSessionId,
          ...(itemIds !== undefined ? { itemIds } : {}),
        });
      } catch {
        return;
      }
      if (closed) return;
      if (begin.invalidatedEntries.length > 0) {
        broadcastFileStatusDelta(begin.accessGeneration, begin.invalidatedEntries, []);
      }
      if (begin.jobCount === 0) return;
      let delta: FileStatusDeltaResult;
      try {
        delta = await fileStatusPolicy.runOrganizerReverify({
          spaceId,
          hostSessionId,
          batchId: begin.batchId,
        });
      } catch {
        return;
      }
      if (closed) return;
      applyBackendMetrics(delta.metrics);
      if (delta.changedEntries.length > 0 || delta.removedItemIds.length > 0) {
        broadcastFileStatusDelta(
          delta.accessGeneration,
          delta.changedEntries,
          delta.removedItemIds,
        );
      }
    });
  }

  function invalidateOrganizerBinding(itemId: string): Promise<void> {
    if (!fileStatusEnabled || closed) return Promise.resolve();
    return enqueueFileStatusMutation(async () => {
      if (closed || !fileStatusPolicy || !fileStatusOpened) return;
      try {
        const delta = await fileStatusPolicy.invalidateOrganizer({
          spaceId,
          hostSessionId,
          itemId,
        });
        if (closed) return;
        applyBackendMetrics(delta.metrics);
        if (delta.changedEntries.length > 0 || delta.removedItemIds.length > 0) {
          broadcastFileStatusDelta(
            delta.accessGeneration,
            delta.changedEntries,
            delta.removedItemIds,
          );
        }
      } catch {}
    });
  }

  function syncFileStatusOnCatalogChange(forceGenerationReset = false) {
    if (!fileStatusEnabled || closed || !fileStatusPolicy) return;
    void enqueueFileStatusMutation(async () => {
      if (closed || !fileStatusPolicy) return;
      try {
        const result = fileStatusOpened
          ? await fileStatusPolicy.syncCatalog({ spaceId, hostSessionId, forceGenerationReset })
          : await fileStatusPolicy.openSession({ spaceId, hostSessionId });
        if (closed) return;
        fileStatusOpened = true;
        applyFileStatusSyncResult(result);
        if (result.newOrganizerItemIds.length > 0) {
          void runOrganizerReverifyInternal(result.newOrganizerItemIds);
        }
      } catch {}
    });
  }

  function emitLocalDrag(
    status: HostDragEvent['status'],
    target: DragTarget,
    peerId: string,
    token: string,
    point: { x: number; y: number } | null,
  ) {
    if (!dragPolicy?.onDrag) return;
    const event: HostDragEvent = {
      status,
      targetKind: target.kind,
      targetId: target.id,
      peerId,
      token,
      point,
    };
    if (target.kind === 'card' && target.parent !== '') {
      event.zoneId = target.parent;
    }
    try { dragPolicy.onDrag(event); } catch { /* Isolate optional UI consumers. */ }
  }

  function recordToken(token: number) {
    if (token > 0 && dragPolicy?.onDragToken) {
      try { dragPolicy.onDragToken(token); } catch {}
    }
  }

  function dragNow(): bigint {
    const raw = dragClockNow();
    const floored = Number.isFinite(raw) && raw > 0 ? BigInt(Math.floor(raw)) : 0n;
    if (floored > lastDragNow) lastDragNow = floored;
    return lastDragNow;
  }

  function clearDragTimer() {
    if (dragTimer !== undefined) {
      dragCancel(dragTimer);
      dragTimer = undefined;
      dragTimerDeadline = undefined;
    }
  }

  function dragEvent(
    status: 'granted' | 'denied' | 'released',
    target: DragTarget,
    peerId: string,
    token: number,
    targetBinding?: string,
  ) {
    const isOrganizerDenied = status === 'denied' && targetBinding === organizerBinding;
    if (status !== 'denied' || isOrganizerDenied) {
      emitLocalDrag(status, target, peerId, String(token), null);
    }
    if (isOrganizerDenied) return;
    const extended = isExtendedTarget(target);
    const payload = utf8Encode(JSON.stringify(encodeDragEvent(status, target, peerId, token)));
    if (status === 'denied') {
      const ch = targetBinding ? channels.get(peerId) : undefined;
      if (!ch || ch.binding !== targetBinding || !ch.dragSubscribed ||
          (extended && !ch.zoneDragSubscribed) || ch.dc.readyState !== 'open') {
        return;
      }
      if (ch.dc.bufferedAmount > 262144) {
        remove(peerId);
        return;
      }
      try { ch.dc.send(payload); } catch { remove(peerId); }
      return;
    }
    // remove() may synchronously broadcast a release. Finish delivering the
    // grant first so every observer sees the same reliable event order.
    const failed: Array<{ id: string; binding: string }> = [];
    for (const [id, ch] of channels) {
      if (!ch.dragSubscribed || (extended && !ch.zoneDragSubscribed) || ch.dc.readyState !== 'open') continue;
      if (ch.dc.bufferedAmount > 262144) {
        failed.push({ id, binding: ch.binding });
        continue;
      }
      try { ch.dc.send(payload); } catch { failed.push({ id, binding: ch.binding }); }
    }
    for (const { id, binding: failedBinding } of failed) {
      if (channels.get(id)?.binding === failedBinding) remove(id);
    }
  }

  function releaseDrag(grant: DragGrant) {
    if (grant.binding === organizerBinding) {
      const peerId = bindingPeers.get(grant.binding) ?? organizerDeviceId;
      bindingPeers.delete(grant.binding);
      organizerLastPreview = undefined;
      organizerDragGeneration = undefined;
      if (peerId) dragEvent('released', grant.target, peerId, grant.token);
      return;
    }
    const peerId = bindingPeers.get(grant.binding);
    bindingPeers.delete(grant.binding);
    if (peerId) {
      const ch = channels.get(peerId);
      if (ch && ch.binding === grant.binding) ch.lastPreview = undefined;
      dragEvent('released', grant.target, peerId, grant.token);
    }
  }

  function scheduleDragTimer() {
    if (closed) {
      clearDragTimer();
      return;
    }
    const nextLease = dragHost.nextDeadline;
    if (nextLease === null) {
      clearDragTimer();
      return;
    }
    const next = dragRoomExpiry !== undefined && dragRoomExpiry < nextLease ? dragRoomExpiry : nextLease;
    if (dragTimer !== undefined && dragTimerDeadline !== undefined && dragTimerDeadline <= next) {
      return;
    }
    clearDragTimer();
    const now = dragNow();
    const delayMs = next > now ? Number(next - now) : 0;
    dragTimerDeadline = next;
    dragTimer = dragSchedule(() => {
      dragTimer = undefined;
      dragTimerDeadline = undefined;
      if (!closed) expireDrags(dragNow());
    }, delayMs);
  }

  function expireDrags(now: bigint) {
    const expired = dragRoomExpiry !== undefined && now >= dragRoomExpiry
      ? dragHost.clear()
      : dragHost.expire(now);
    for (const grant of expired) releaseDrag(grant);
    scheduleDragTimer();
  }

  function updateDragRoomExpiry(expiresAtMs: number | null) {
    if (expiresAtMs === null) {
      dragRoomExpiry = undefined;
      return;
    }
    if (!Number.isSafeInteger(expiresAtMs)) return;
    const remaining = Math.max(0, expiresAtMs - Date.now());
    dragRoomExpiry = dragNow() + BigInt(remaining);
  }

  function updateDragGeneration(genStr: string) {
    if (!isRevision(genStr)) return;
    const gen = BigInt(genStr);
    if (activeDragGeneration === gen) return;
    if (activeDragGeneration !== undefined && gen < activeDragGeneration) return;
    const previous = activeDragGeneration;
    activeDragGeneration = gen;
    // Transitioning from undefined to the initial generation must preserve any
    // drag the organizer already started before the first guest synchronized.
    if (previous !== undefined) {
      for (const grant of dragHost.clear()) releaseDrag(grant);
      organizerLastPreview = undefined;
      organizerDragGeneration = undefined;
      for (const ch of channels.values()) {
        if (ch.sentGeneration !== genStr) {
          ch.dragSubscribed = false;
          ch.zoneDragSubscribed = false;
          ch.lastPreview = undefined;
        }
      }
    }
    scheduleDragTimer();
  }

  // An empty or incomplete native lookup cannot prove that a write is
  // independent of the current leases. Rust still validates the signed write.
  function blockedByDragLookup(check: DragOperationTargetsInfo): boolean {
    return !isRevision(check.generation) || BigInt(check.generation) !== activeDragGeneration ||
      !Array.isArray(check.targets) || check.targets.length === 0 ||
      check.targets.some(t => !t || !isOpId(t.id) ||
        (t.kind !== 'zone' && t.kind !== 'card') ||
        (t.parent !== '' && (t.kind !== 'card' || !isOpId(t.parent))) ||
        dragHost.occupied(t));
  }

  function enqueueMutation(fn: () => Promise<void>): Promise<void> {
    const task = mutationChain.then(fn, fn);
    mutationChain = task.then(() => {}, () => {});
    return task;
  }

  function remove(id: string) {
    const old = channels.get(id);
    if (!old) return;
    channels.delete(id);
    for (const [key, pending] of pendingTransfers) {
      if (pending.requester === id) pendingTransfers.delete(key);
    }
    for (const slot of [...transfers.values()]) {
      if (slot.owner === old || slot.requester === old) retire(slot, 'disconnected');
    }
    if (fileStatusEnabled && old.fileStatusCheckSessionId && !closed) {
      const oldBinding = old.binding;
      void enqueueFileStatusMutation(async () => {
        if (closed || !fileStatusPolicy || !fileStatusOpened) return;
        try {
          const delta = await fileStatusPolicy.disconnectPeer({
            spaceId,
            hostSessionId,
            peerId: id,
            connectionBinding: oldBinding,
          });
          if (closed) return;
          applyBackendMetrics(delta.metrics);
          if (delta.changedEntries.length > 0 || delta.removedItemIds.length > 0) {
            broadcastFileStatusDelta(
              delta.accessGeneration,
              delta.changedEntries,
              delta.removedItemIds,
            );
          }
        } catch {}
      });
    }
    for (const grant of dragHost.cancel(old.binding)) releaseDrag(grant);
    scheduleDragTimer();
    old.cursor?.close();
    clearTimeout(old.timer);
    old.dc.close();
    old.pc.close();
  }
  let latest = -1n;
  let closed = false;
  // Announce only a confirmed revision or a validated zone_delta v1 built by native policy.
  // Each peer must still pass native authorization. Never notify a channel before its first page.
  function sendPlain(peerId: string, channel: Channel, target: bigint) {
    const { dc } = channel;
    if (channels.get(peerId) !== channel || dc.readyState !== 'open' || dc.bufferedAmount > 262144) {
      return remove(peerId);
    }
    try {
      dc.send(utf8Encode(JSON.stringify({ type: 'SPACE_CATALOG_CHANGED', revision: String(target) })));
      channel.notified = target;
    } catch { remove(peerId); }
  }
  function announce(peerId: string, channel: Channel) {
    if (channel.notified === undefined || channel.notified >= latest) return;
    if (channel.draining) return;
    const { dc } = channel;
    if (dc.readyState !== 'open' || dc.bufferedAmount > 262144) return remove(peerId);
    const target = latest;
    const canDelta = change !== undefined &&
      channel.catalogVersion === 2 &&
      channel.completed === true &&
      channel.sentRevision !== undefined &&
      channel.sentGeneration !== undefined &&
      target === channel.sentRevision + 1n;
    if (!canDelta) {
      sendPlain(peerId, channel, target);
      return;
    }
    const baseRevision = String(channel.sentRevision);
    const baseGeneration = channel.sentGeneration!;
    const maxBytes = Math.min(channel.pc.sctp?.maxMessageSize || 65536, 65536);
    channel.draining = true;
    channel.notifyChain = channel.notifyChain.then(async () => {
      if (channels.get(peerId) !== channel || dc.readyState !== 'open') return;
      try {
        const raw = await change({
          spaceId, peerId, peerKey: channel.peerKey, baseRevision, baseGeneration, maxBytes,
        });
        if (channels.get(peerId) !== channel || dc.readyState !== 'open') return;
        const payload = utf8Encode(raw);
        let parsed: Record<string, unknown> | undefined;
        try { parsed = JSON.parse(raw); } catch { parsed = undefined; }
        if (payload.byteLength <= maxBytes &&
            parsed?.type === 'SPACE_CATALOG_CHANGED' &&
            isRevision(parsed.revision) &&
            parsed.zone_delta !== undefined &&
            parsed.base === baseRevision &&
            BigInt(parsed.revision) === target &&
            channel.completed === true &&
            channel.sentRevision === BigInt(baseRevision) &&
            channel.sentGeneration === baseGeneration) {
          dc.send(payload);
          channel.sentRevision = target;
          channel.notified = target;
        } else {
          const fallbackTarget = latest >= target ? latest : target;
          if (channel.notified === undefined || channel.notified < fallbackTarget) {
            sendPlain(peerId, channel, fallbackTarget);
          }
        }
      } catch {
        if (channels.get(peerId) === channel) remove(peerId);
        return;
      } finally {
        channel.draining = false;
      }
      if (channels.get(peerId) === channel && channel.notified !== undefined && channel.notified < latest) {
        announce(peerId, channel);
      }
    });
  }
  function notifyCatalogChangedInternal(revision: unknown, priorityPeerId?: string): boolean {
    if (closed || !isRevision(revision)) return false;
    const next = BigInt(revision);
    if (next <= latest) return false;
    latest = next;
    if (fileStatusEnabled) {
      syncFileStatusOnCatalogChange(false);
    }
    if (priorityPeerId) {
      const priority = channels.get(priorityPeerId);
      if (priority) announce(priorityPeerId, priority);
    }
    for (const [id, channel] of channels) {
      if (id === priorityPeerId) continue;
      announce(id, channel);
    }
    return true;
  }
  function notifyCatalogChanged(revision: unknown): boolean {
    return notifyCatalogChangedInternal(revision);
  }
  function start(peerId: string, peerKey: string) {
    if (!iceServers) return;
    remove(peerId);
    const binding = `${peerId}:${++connectionSeq}`;
    const pc = createPeer({ iceServers });
    const dc = pc.createDataChannel('downdone-space-v1', { ordered: true });
    dc.binaryType = 'arraybuffer';
    let verified = false;
    let catalogVersion: 1 | 2 | undefined;
    let zoneCommandsAdvertised = false;
    let continuation: { revision: string; offset: number; generation?: string } | undefined;
    let queued = 0;
    let commands = Promise.resolve();
    let queue = Promise.resolve();
    const early: RTCIceCandidateInit[] = [];
    const active = () => channels.get(peerId)?.binding === binding;
    const stop = () => { if (active()) remove(peerId); };
    const timer = setTimeout(stop, 30000);

    async function receive(event: Extract<SpaceHostEvent, { type: 'answer' | 'ice' }>) {
      if (!active()) return;
      if (event.type === 'answer') {
        if (verified || relay.test(event.sdp)) return stop();
        await pc.setRemoteDescription({ type: 'answer', sdp: event.sdp });
        if (!active()) return;
        verified = true;
        for (const candidate of early.splice(0)) await pc.addIceCandidate(candidate);
      } else {
        if (!event.candidate.candidate || relay.test(event.candidate.candidate)) return;
        if (verified) await pc.addIceCandidate(event.candidate);
        else if (early.length < 64) early.push(event.candidate);
        else stop();
      }
    }
    channels.set(peerId, {
      binding, pc, dc, peerKey, timer,
      fileStatusQueue: [],
      fileStatusQueueHead: 0,
      fileStatusQueueBytes: 0,
      fileStatusMaxFrameBytes: FILE_STATUS_LIMITS.maxFrameBytes,
      fileStatusQueuedFrames: 0,
      fileStatusChain: Promise.resolve(),
      notifyChain: Promise.resolve(),
      receive(event) {
        queue = queue.then(() => receive(event)).catch(stop);
      },
    });
    if (fileStatusEnabled) {
      dc.onbufferedamountlow = () => {
        if (!active()) return;
        pumpFileStatusSubscriber(peerId, binding);
      };
    }
    pc.onicecandidate = ({ candidate }) => {
      if (!active() || !candidate?.candidate || relay.test(candidate.candidate)) return;
      try { signal.sendIce(peerId, candidate); } catch { stop(); }
    };
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === 'closed' || pc.connectionState === 'failed') stop();
    };
    pc.ondatachannel = ({ channel: side }) => {
      const ch = channels.get(peerId);
      const generation = ch?.sentGeneration;
      if (!active() || !verified || !ch?.completed || !generation || !ch.cursorSupported || ch.cursor) {
        side.close();
        return;
      }
      ch.cursor = cursors.accept(
        side,
        peerId,
        peerKey,
        generation,
        () => active() && ch.completed === true && ch.cursorSupported === true && dc.readyState === 'open',
        pc.sctp?.maxMessageSize || 65536,
        {
          onGeneration: gen => updateDragGeneration(String(gen)),
          onDetach: () => {
            const cur = channels.get(peerId);
            if (!cur || cur.binding !== binding) return;
            cur.dragSubscribed = false;
            cur.zoneDragSubscribed = false;
            cur.lastPreview = undefined;
            for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
            scheduleDragTimer();
          },
          onMessage: (data, info) => {
            if (!isDragPreviewFrame(data)) return false;
            if (!dragEnabled || closed || !active()) return true;
            const cur = channels.get(peerId);
            if (!cur || !cur.dragSubscribed || !cur.completed ||
                cur.sentGeneration !== info.generation || info.role !== 'member' ||
                activeDragGeneration === undefined || BigInt(cur.sentGeneration) !== activeDragGeneration) {
              return true;
            }
            if (info.expiresAtMs !== null) {
              updateDragRoomExpiry(info.expiresAtMs);
            }
            const now = dragNow();
            if (dragRoomExpiry !== undefined && now >= dragRoomExpiry) {
              expireDrags(now);
              return true;
            }
            const lease = dragHost.lease(binding);
            if (!lease || (isExtendedTarget(lease.target) && !cur.zoneDragSubscribed)) {
              return true;
            }
            if (data.byteLength > 1024 || (cur.lastPreview !== undefined && now < cur.lastPreview + 50n)) {
              return true;
            }
            const frame = decodeDragPreview(data);
            if (!frame) return true;
            const updated = dragHost.preview(binding, Number(frame.token), frame.seq, frame.x, frame.y, now);
            if (!updated) return true;
            cur.lastPreview = now;
            emitLocalDrag('preview', updated.target, peerId, frame.token, { x: frame.x, y: frame.y });
            const extended = isExtendedTarget(updated.target);
            const relayBytes = utf8Encode(JSON.stringify({
              type: 'SPACE_DRAG_PREVIEW',
              token: frame.token,
              seq: String(frame.seq),
              x: String(frame.x),
              y: String(frame.y),
            }));
            for (const [otherId, otherCh] of channels) {
              if (otherId === peerId || !otherCh.dragSubscribed ||
                  (extended && !otherCh.zoneDragSubscribed) || !otherCh.completed ||
                  otherCh.sentGeneration !== info.generation) {
                continue;
              }
              otherCh.cursor?.sendUnordered(relayBytes);
            }
            scheduleDragTimer();
            return true;
          },
        },
      );
    };
    dc.onopen = () => clearTimeout(timer);
    dc.onclose = dc.onerror = stop;
    async function processFrame(data: ArrayBuffer) {
      if (!active()) return;
      if (dc.readyState !== 'open' || dc.bufferedAmount > 262144) return stop();
      const request = JSON.parse(utf8Decode(new Uint8Array(data)));
      const { type, revision, offset } = request;
      const maxBytes = Math.min(pc.sctp?.maxMessageSize || 65536, 65536);
      if (type === 'SPACE_DRAG_SUBSCRIBE') {
        const ch = channels.get(peerId);
        const sub = decodeDragSubscribe(data);
        if (!sub || !dragEnabled || !ch || ch.catalogVersion !== 2 || !ch.completed || !ch.dragSupported || !ch.sentGeneration) {
          return;
        }
        if (BigInt(ch.sentGeneration) !== activeDragGeneration) return;
        if (sub.zone_drag_version === 1) {
          if (!zoneDragEnabled || !ch.zoneDragSupported) return;
          ch.dragSubscribed = true;
          ch.zoneDragSubscribed = true;
          return;
        }
        ch.dragSubscribed = true;
        ch.zoneDragSubscribed = false;
        const existing = dragHost.lease(binding);
        if (existing && isExtendedTarget(existing.target)) {
          for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
          scheduleDragTimer();
        }
        return;
      }
      if (type === 'SPACE_DRAG_CANCEL') {
        const ch = channels.get(peerId);
        if (!dragEnabled || !ch?.dragSubscribed) return;
        expireDrags(dragNow());
        const cancel = decodeDragCancel(data);
        if (!cancel) return;
        const lease = dragHost.lease(binding);
        if (lease && cancel.token === String(lease.token)) {
          for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
          scheduleDragTimer();
        }
        return;
      }
      if (type === 'SPACE_DRAG_BEGIN') {
        const ch = channels.get(peerId);
        if (!dragEnabled || !ch?.dragSubscribed || !ch.completed) return;
        const begin = decodeDragBegin(data, Boolean(ch.zoneDragSubscribed));
        if (!begin) return;
        let requestedTarget: DragTarget;
        let targetRequest: DragTargetRequest;
        if ('item_id' in begin) {
          requestedTarget = { kind: 'card', id: begin.item_id, parent: '' };
          targetRequest = {
            spaceId, peerId, peerKey,
            itemId: begin.item_id,
            targetKind: 'card',
            targetId: begin.item_id,
            revision: begin.revision,
          };
        } else if (begin.target_kind === 'zone') {
          requestedTarget = { kind: 'zone', id: begin.target_id, parent: '' };
          targetRequest = {
            spaceId, peerId, peerKey,
            targetKind: 'zone',
            targetId: begin.target_id,
            revision: begin.revision,
          };
        } else {
          requestedTarget = { kind: 'card', id: begin.target_id, parent: begin.zone_id };
          targetRequest = {
            spaceId, peerId, peerKey,
            itemId: begin.target_id,
            targetKind: 'card',
            targetId: begin.target_id,
            revision: begin.revision,
            zoneId: begin.zone_id,
            zoneRevision: begin.zone_revision,
          };
        }
        const extended = isExtendedTarget(requestedTarget);
        await enqueueMutation(async () => {
          const cur = channels.get(peerId);
          if (closed || !active() || !cur?.dragSubscribed || !cur.completed || !cur.sentGeneration ||
              (extended && !cur.zoneDragSubscribed)) return;
          let info: DragTargetInfo;
          try {
            info = await dragPolicy!.target(targetRequest);
          } catch {
            stop();
            return;
          }
          const still = channels.get(peerId);
          if (closed || !active() || !still?.dragSubscribed || !still.completed || !still.sentGeneration ||
              (extended && !still.zoneDragSubscribed)) return;
          if (info.expiresAtMs !== null) updateDragRoomExpiry(info.expiresAtMs);
          if (isRevision(info.generation) &&
              (activeDragGeneration === undefined || BigInt(info.generation) > activeDragGeneration)) {
            updateDragGeneration(info.generation);
          }
          const now = dragNow();
          const metadataMatches =
            (info.targetKind === undefined || info.targetKind === requestedTarget.kind) &&
            (info.targetId === undefined || info.targetId === requestedTarget.id) &&
            (info.zoneId === undefined || (info.zoneId ?? '') === requestedTarget.parent);
          const allowed = info.allowed === true &&
            metadataMatches &&
            typeof info.version === 'string' && info.version.length > 0 &&
            info.generation === still.sentGeneration && BigInt(still.sentGeneration) === activeDragGeneration &&
            (info.expiresAtMs === null || Date.now() < info.expiresAtMs) &&
            still.dragSubscribed === true &&
            (!extended || still.zoneDragSubscribed === true);
          const res = dragHost.begin(
            binding,
            allowed,
            requestedTarget,
            info.version,
            now,
          );
          for (const exp of res.expired) releaseDrag(exp);
          if (res.value) {
            bindingPeers.set(binding, peerId);
            recordToken(res.value.token);
            dragEvent('granted', res.value.target, peerId, res.value.token);
          } else {
            dragEvent('denied', requestedTarget, peerId, 0, binding);
          }
          scheduleDragTimer();
        });
        return;
      }
      if (type === 'SPACE_MOVE') {
        if (!move || typeof request.operation !== 'string') return stop();
        await enqueueMutation(async () => {
          if (closed || !active() || dc.readyState !== 'open') return;
          const ch = channels.get(peerId);
          expireDrags(dragNow());
          let op: Record<string, unknown> | undefined;
          try { op = JSON.parse(request.operation) as Record<string, unknown>; } catch { op = undefined; }
          const opId = op && typeof op.op_id === 'string' && isOpId(op.op_id) ? op.op_id : undefined;
          const sendDeniedMove = (id: string) => {
            if (!active()) return;
            const reply = utf8Encode(JSON.stringify({ type: 'SPACE_MOVE_RESULT', id, status: 'denied' }));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          };
          if ('drag_token' in request) {
            if (!opId) return stop();
            const targetId = op && typeof op.target_item_id === 'string' && op.target_item_id.length > 0
              ? op.target_item_id : null;
            const baseRev = extractTopLevelUint64(request.operation, 'base_item_revision');
            const opGen = extractTopLevelUint64(request.operation, 'access_generation');
            let payloadX = NaN;
            let payloadY = NaN;
            if (op && typeof op.payload_json === 'string') {
              try {
                const payload = JSON.parse(op.payload_json) as { board_position?: { x?: unknown; y?: unknown } };
                if (typeof payload?.board_position?.x === 'number' && typeof payload?.board_position?.y === 'number') {
                  payloadX = payload.board_position.x;
                  payloadY = payload.board_position.y;
                }
              } catch {}
            }
            const validFields = Boolean(
              op && op.action === 'move_item' && targetId && op.author_device_id === peerId &&
              baseRev !== null && opGen !== null &&
              isWorldCoord(payloadX) && isWorldCoord(payloadY),
            );
            let fin: ReturnType<typeof dragHost.finish> | undefined;
            if (dragEnabled && ch?.dragSubscribed && ch.completed && isDragToken(request.drag_token)) {
              fin = dragHost.finish(
                binding,
                Number(request.drag_token),
                validFields ? { kind: 'card', id: targetId!, parent: '' } : null,
                validFields && opGen === ch.sentGeneration ? baseRev : null,
                normalizeZero(payloadX),
                normalizeZero(payloadY),
                dragNow(),
              );
              if (fin.released) {
                releaseDrag(fin.released);
                scheduleDragTimer();
              }
            }
            if (!validFields || opGen !== ch?.sentGeneration || !fin?.value) {
              sendDeniedMove(opId);
              return;
            }
          } else if (dragHost.nextDeadline !== null) {
            if (op && typeof op.target_item_id === 'string' && op.target_item_id.length > 0 &&
                dragHost.occupied({ kind: 'card', id: op.target_item_id, parent: '' })) {
              if (!opId) return stop();
              sendDeniedMove(opId);
              return;
            }
            if (dragPolicy?.operationTargets) {
              if (!opId) return stop();
              let check: DragOperationTargetsInfo;
              try {
                check = await dragPolicy.operationTargets({ spaceId, peerId, peerKey, operationJson: request.operation });
              } catch {
                stop();
                return;
              }
              if (closed || !active() || dc.readyState !== 'open') return;
              if (check.expiresAtMs !== null) updateDragRoomExpiry(check.expiresAtMs);
              expireDrags(dragNow());
              if (isRevision(check.generation) &&
                  (activeDragGeneration === undefined || BigInt(check.generation) > activeDragGeneration)) {
                updateDragGeneration(check.generation);
              }
              if (blockedByDragLookup(check)) {
                sendDeniedMove(opId);
                return;
              }
            }
          }
          // The device and key come from the authenticated channel. Preserve the
          // operation's JSON exactly, including UInt64 fields and signed payload.
          const result = JSON.parse(await move({ spaceId, peerId, peerKey, operationJson: request.operation }));
          const { id, status } = result;
          if (result.type !== 'SPACE_MOVE_RESULT' || typeof id !== 'string' || !id ||
              !['applied', 'duplicate', 'conflict', 'denied'].includes(status) ||
              (status === 'applied' && !isRevision(result.revision))) return stop();
          if (active()) {
            const reply = utf8Encode(JSON.stringify({ type: 'SPACE_MOVE_RESULT', id, status }));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          }
          // Even if the sender disconnected while the move was being committed,
          // notify remaining readers. Do not acknowledge a replaced connection.
          if (status === 'applied' && notifyCatalogChangedInternal(result.revision)) {
            if (iceServers !== undefined) {
              try { onCatalogChanged?.(result.revision); } catch {}
            }
          }
        });
        return;
      }
      if (type === 'SPACE_ZONE_COMMAND') {
        if (!zone || catalogVersion !== 2 || !zoneCommandsAdvertised || typeof request.operation !== 'string' ||
            utf8Encode(request.operation).byteLength > 4096) return stop();
        await enqueueMutation(async () => {
          if (closed || !active() || dc.readyState !== 'open') return;
          const ch = channels.get(peerId);
          expireDrags(dragNow());
          let op: Record<string, unknown> | undefined;
          try {
            const parsed = JSON.parse(request.operation);
            if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
              op = parsed as Record<string, unknown>;
            }
          } catch {
            op = undefined;
          }
          const opId = op && typeof op.op_id === 'string' && isOpId(op.op_id) ? op.op_id : undefined;
          const sendDeniedZone = (id: string) => {
            if (!active()) return;
            const reply = utf8Encode(JSON.stringify({ type: 'SPACE_ZONE_RESULT', id, status: 'denied' }));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          };
          if ('drag_token' in request) {
            if (!opId) return stop();
            if (!zoneDragEnabled || !ch?.zoneDragSubscribed || !ch.completed || !ch.sentGeneration ||
                !isDragToken(request.drag_token)) {
              sendDeniedZone(opId);
              return;
            }
            const tokenNum = Number(request.drag_token);
            const parsed = parseZoneCommandDragSpec(request.operation, op!, spaceId, peerId);
            if (!parsed || parsed.accessGeneration !== ch.sentGeneration ||
                activeDragGeneration === undefined || BigInt(ch.sentGeneration) !== activeDragGeneration) {
              const lease = dragHost.lease(binding);
              if (lease && lease.token === tokenNum) {
                for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
                scheduleDragTimer();
              }
              sendDeniedZone(opId);
              return;
            }
            const fin = dragHost.finish(
              binding,
              tokenNum,
              parsed.spec.target,
              parsed.spec.version,
              parsed.spec.x,
              parsed.spec.y,
              dragNow(),
            );
            if (fin.released) {
              releaseDrag(fin.released);
              scheduleDragTimer();
            }
            if (!fin.value) {
              sendDeniedZone(opId);
              return;
            }
            if (closed || !active() || dc.readyState !== 'open') return;
          } else if (dragHost.nextDeadline !== null) {
            if (dragPolicy?.operationTargets) {
              if (!opId) return stop();
              let check: DragOperationTargetsInfo;
              try {
                check = await dragPolicy.operationTargets({ spaceId, peerId, peerKey, operationJson: request.operation });
              } catch {
                stop();
                return;
              }
              if (closed || !active() || dc.readyState !== 'open') return;
              if (check.expiresAtMs !== null) updateDragRoomExpiry(check.expiresAtMs);
              expireDrags(dragNow());
              if (isRevision(check.generation) &&
                  (activeDragGeneration === undefined || BigInt(check.generation) > activeDragGeneration)) {
                updateDragGeneration(check.generation);
              }
              if (blockedByDragLookup(check)) {
                sendDeniedZone(opId);
                return;
              }
            } else {
              let occupied = false;
              if (op && typeof op.target_item_id === 'string' && op.target_item_id.length > 0 &&
                  dragHost.occupied({ kind: 'card', id: op.target_item_id, parent: '' })) {
                occupied = true;
              }
              if (!occupied && op && typeof op.payload_json === 'string') {
                try {
                  const p = JSON.parse(op.payload_json) as Record<string, unknown>;
                  for (const key of ['zone_id', 'target_zone_id', 'source_zone_id']) {
                    const zid = p?.[key];
                    if (typeof zid === 'string' && zid.length > 0 &&
                        dragHost.occupied({ kind: 'zone', id: zid, parent: '' })) {
                      occupied = true;
                      break;
                    }
                  }
                } catch {}
              }
              if (occupied) {
                if (!opId) return stop();
                sendDeniedZone(opId);
                return;
              }
            }
          }
          // Preserve the operation's raw JSON string verbatim so signed UInt64
          // values and payload_json are never re-serialized through JS Number.
          const result = JSON.parse(await zone({ spaceId, peerId, peerKey, operationJson: request.operation }));
          const { id, status } = result;
          if (result.type !== 'SPACE_ZONE_RESULT' || !isOpId(id) ||
              !['applied', 'duplicate', 'conflict', 'denied'].includes(status) ||
              (status === 'denied' ? result.revision !== undefined : !isRevision(result.revision))) return stop();
          if (active()) {
            const payload = status === 'denied'
              ? { type: 'SPACE_ZONE_RESULT', id, status }
              : { type: 'SPACE_ZONE_RESULT', id, status, revision: result.revision };
            const reply = utf8Encode(JSON.stringify(payload));
            if (dc.readyState !== 'open' || reply.byteLength > Math.min(512, maxBytes)) stop();
            else {
              try { dc.send(reply); } catch { stop(); }
            }
          }
          // Send result before notifying the author, prioritize the author's
          // delta ahead of other readers, and still notify remaining readers
          // even if the author disconnected while the write committed.
          if (status === 'applied' && notifyCatalogChangedInternal(result.revision, peerId)) {
            if (iceServers !== undefined) {
              try { onCatalogChanged?.(result.revision); } catch {}
            }
          }
        });
        return;
      }
      if (type !== 'SPACE_SYNC_REQUEST') return stop();
      const version = request.catalog_version === undefined ? 1 : request.catalog_version;
      if ((version !== 1 && version !== 2) || (catalogVersion !== undefined && catalogVersion !== version)) return stop();
      const generation = request.access_generation;
      if (revision !== undefined || offset !== undefined || generation !== undefined) {
        // Bind each cursor to the last page on this authenticated connection.
        if (!continuation || revision !== continuation.revision || offset !== continuation.offset ||
            generation !== continuation.generation) return stop();
      } else {
        const ch = channels.get(peerId);
        if (ch) {
          ch.completed = false;
          ch.sentRevision = undefined;
          ch.sentGeneration = undefined;
        }
      }
      const raw = await page({
        spaceId, peerId, peerKey, revision: revision ?? null, offset: offset ?? 0, maxBytes,
        ...(version === 2 && { catalogVersion: 2 as const, accessGeneration: generation }),
      });
      if (!active()) return;
      let payload = utf8Encode(raw);
      if (payload.byteLength > maxBytes || dc.readyState !== 'open') return stop();
      const snapshot = JSON.parse(raw);
      if (snapshot.type !== 'SPACE_CATALOG_SNAPSHOT' || !isRevision(snapshot.revision)) return stop();
      if (version === 2 && (snapshot.catalog_version !== 2 || snapshot.space_id !== spaceId ||
          !isRevision(snapshot.access_generation) || !Array.isArray(snapshot.zones) ||
          (snapshot.zone_commands_version !== undefined && snapshot.zone_commands_version !== 1) ||
          (snapshot.drag_version !== undefined && snapshot.drag_version !== 1) ||
          (snapshot.zone_drag_version !== undefined && snapshot.zone_drag_version !== 1) ||
          (snapshot.transfer_control_version !== undefined && snapshot.transfer_control_version !== 1) ||
          (snapshot.direct_link_version !== undefined && snapshot.direct_link_version !== 1) ||
          (snapshot.file_status_version !== undefined && snapshot.file_status_version !== 1))) return stop();
      if (version === 1 && (snapshot.catalog_version === 2 || snapshot.zones !== undefined ||
          snapshot.zone_commands_version !== undefined || snapshot.drag_version !== undefined ||
          snapshot.transfer_control_version !== undefined || snapshot.direct_link_version !== undefined ||
          snapshot.zone_drag_version !== undefined || snapshot.file_status_version !== undefined)) return stop();
      const { next } = snapshot;
      if (next !== undefined && (!Number.isSafeInteger(next) || next <= snapshot.offset ||
          next > (version === 2 ? 40000 : 20000))) return stop();
      let stripped = false;
      if (!fileStatusEnabled && snapshot.file_status_version !== undefined) {
        delete snapshot.file_status_version;
        stripped = true;
      }
      if ((!directPolicy?.organizer() || snapshot.file_status_version !== 1) &&
          snapshot.transfer_control_version !== undefined) {
        delete snapshot.transfer_control_version;
        stripped = true;
      }
      if (snapshot.transfer_control_version !== 1 && snapshot.direct_link_version !== undefined) {
        delete snapshot.direct_link_version;
        stripped = true;
      }
      if (!dragEnabled && (snapshot.drag_version !== undefined || snapshot.zone_drag_version !== undefined)) {
        delete snapshot.drag_version;
        delete snapshot.zone_drag_version;
        stripped = true;
      } else if (snapshot.zone_drag_version !== undefined && (
        !zoneDragEnabled ||
        snapshot.zone_commands_version !== 1 ||
        snapshot.cursor_version !== 1 ||
        snapshot.drag_version !== 1
      )) {
        delete snapshot.zone_drag_version;
        stripped = true;
      }
      if (stripped) {
        payload = utf8Encode(JSON.stringify(snapshot));
        if (payload.byteLength > maxBytes) return stop();
      }
      catalogVersion = version;
      // Offset zero starts a new snapshot, including a restart after a stale cursor.
      zoneCommandsAdvertised = snapshot.zone_commands_version === 1 &&
        (snapshot.offset === 0 || zoneCommandsAdvertised);
      continuation = next === undefined ? undefined :
        { revision: snapshot.revision, offset: next, generation: snapshot.access_generation };
      if (version === 2) updateDragGeneration(snapshot.access_generation);
      const channel = channels.get(peerId)!;
      const sent = BigInt(snapshot.revision);
      const prevGeneration = channel.sentGeneration;
      channel.catalogVersion = version;
      channel.cursorSupported = version === 2 && snapshot.cursor_version === 1 &&
        (snapshot.offset === 0 || channel.cursorSupported === true);
      channel.dragSupported = dragEnabled && channel.cursorSupported && snapshot.drag_version === 1 &&
        (snapshot.offset === 0 || channel.dragSupported === true);
      channel.zoneDragSupported = zoneDragEnabled && channel.dragSupported &&
        zoneCommandsAdvertised && snapshot.zone_drag_version === 1 &&
        (snapshot.offset === 0 || channel.zoneDragSupported === true);
      channel.fileStatusSupported = fileStatusEnabled && version === 2 &&
        snapshot.file_status_version === 1 &&
        (snapshot.offset === 0 || channel.fileStatusSupported === true);
      channel.transferSupported = channel.fileStatusSupported && snapshot.transfer_control_version === 1 &&
        (snapshot.offset === 0 || channel.transferSupported === true);
      channel.directSupported = channel.transferSupported && snapshot.direct_link_version === 1 &&
        (snapshot.offset === 0 || channel.directSupported === true);
      if (!channel.transferSupported || (channel.fileStatusGeneration !== undefined &&
          channel.fileStatusGeneration !== snapshot.access_generation)) channel.transferSubscribed = false;
      if (!channel.transferSubscribed || !channel.directSupported) channel.directSubscribed = false;
      revalidateTransfers();
      if (!channel.fileStatusSupported && channel.fileStatusSubscribed) {
        resetSubscriberFileStatus(channel);
      }
      if (!channel.cursorSupported) {
        channel.cursor?.close();
        channel.cursor = undefined;
      }
      if (!channel.dragSupported) {
        channel.dragSubscribed = false;
        channel.zoneDragSubscribed = false;
        channel.lastPreview = undefined;
        for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
        scheduleDragTimer();
      } else if (!channel.zoneDragSupported) {
        channel.zoneDragSubscribed = false;
        const existing = dragHost.lease(binding);
        if (existing && isExtendedTarget(existing.target)) {
          channel.lastPreview = undefined;
          for (const grant of dragHost.cancel(binding)) releaseDrag(grant);
          scheduleDragTimer();
        }
      }
      if (next === undefined && version === 2) {
        if (prevGeneration !== undefined && prevGeneration !== snapshot.access_generation) {
          channel.dragSubscribed = false;
          channel.zoneDragSubscribed = false;
          channel.lastPreview = undefined;
        }
        channel.completed = true;
        channel.sentRevision = sent;
        channel.sentGeneration = snapshot.access_generation;
      } else {
        channel.completed = false;
        channel.sentRevision = undefined;
        channel.sentGeneration = undefined;
      }
      dc.send(payload);
      if (next === undefined && version === 2) {
        channel.cursor?.refresh(snapshot.access_generation);
      }
      if (channel.notified === undefined || sent > channel.notified) channel.notified = sent;
      announce(peerId, channel);
    }
    async function processFileStatusFrame(type: string, data: ArrayBuffer) {
      if (closed || !active() || !fileStatusEnabled || !fileStatusPolicy) return;
      const ch = channels.get(peerId);
      if (!ch || ch.catalogVersion !== 2 || !ch.completed || !ch.fileStatusSupported) return;
      const maxNegotiated = Math.min(
        FILE_STATUS_LIMITS.maxFrameBytes,
        pc.sctp?.maxMessageSize && pc.sctp.maxMessageSize > 0
          ? Math.floor(pc.sctp.maxMessageSize)
          : FILE_STATUS_LIMITS.maxFrameBytes,
      );
      if (type === FILE_STATUS_TYPES.SUBSCRIBE) {
        const sub = decodeSubscribeFrame(data, Math.min(FILE_STATUS_LIMITS.maxControlFrameBytes, maxNegotiated));
        if (!sub) return;
        await enqueueFileStatusMutation(async () => {
          const cur = channels.get(peerId);
          if (closed || !active() || !cur || cur.binding !== binding || !cur.completed ||
              !cur.fileStatusSupported || !fileStatusPolicy) {
            return;
          }
          if (!fileStatusOpened) {
            try {
              const opened = await fileStatusPolicy.openSession({ spaceId, hostSessionId });
              if (closed) return;
              fileStatusOpened = true;
              applyFileStatusSyncResult(opened);
            } catch {
              return;
            }
          }
          let res: FileStatusSubscribeResult;
          try {
            res = await fileStatusPolicy.subscribe({
              spaceId,
              hostSessionId,
              peerId,
              peerKey,
              connectionBinding: binding,
              accessGeneration: sub.access_generation,
            });
          } catch {
            return;
          }
          const still = channels.get(peerId);
          if (closed || !active() || !still || still.binding !== binding || !still.completed ||
              !still.fileStatusSupported || still.sentGeneration !== res.accessGeneration) {
            return;
          }
          applyBackendMetrics(res.metrics);
          if (still.fileStatusCheckSessionId && still.fileStatusCheckSessionId !== res.checkSessionId) {
            still.transferSubscribed = false;
            still.directSubscribed = false;
            revalidateTransfers();
          }
          still.fileStatusMaxFrameBytes = maxNegotiated;
          still.fileStatusCheckSessionId = res.checkSessionId;
          still.fileStatusGeneration = res.accessGeneration;
          still.fileStatusSubscribed = true;

          // Keep lastPublicFileStatuses authoritative with backend snapshot on initial open/new owner.
          for (const entry of res.snapshotEntries) {
            if (isValidPublicEntry(entry)) lastPublicFileStatuses.set(entry.item_id, entry);
          }
          if (res.isNewOwnerSession && res.ownerChangedEntries.length > 0) {
            broadcastFileStatusDelta(
              res.accessGeneration,
              res.ownerChangedEntries,
              [],
              peerId,
            );
          }
          const sessionFrame = encodeSessionFrame({
            space_id: spaceId,
            access_generation: res.accessGeneration,
            check_session_id: res.checkSessionId,
          }, Math.min(FILE_STATUS_LIMITS.maxControlFrameBytes, maxNegotiated));
          if (sessionFrame && still.dc.readyState === 'open') {
            try {
              still.dc.send(sessionFrame);
              fileStatusMetricsState.bytesSent += sessionFrame.byteLength;
            } catch {
              if (channels.get(peerId)?.binding === binding) remove(peerId);
              return;
            }
          }
          startFileStatusSnapshot(peerId, still, res.accessGeneration);
        });
        return;
      }
      if (type === FILE_STATUS_TYPES.REPORT) {
        const frame = decodeReportFrame(data, Math.min(FILE_STATUS_LIMITS.maxFrameBytes, Math.max(ch.fileStatusMaxFrameBytes, 1)));
        if (!frame || frame.space_id !== spaceId) {
          fileStatusMetricsState.rejectedReports += 1;
          return;
        }
        await enqueueFileStatusMutation(async () => {
          const cur = channels.get(peerId);
          if (closed || !active() || !cur || cur.binding !== binding || !cur.fileStatusSubscribed ||
              !cur.fileStatusCheckSessionId || cur.fileStatusGeneration !== frame.access_generation ||
              cur.fileStatusCheckSessionId !== frame.check_session_id || !fileStatusPolicy) {
            fileStatusMetricsState.rejectedReports += 1;
            return;
          }
          let delta: FileStatusDeltaResult;
          try {
            delta = await fileStatusPolicy.report({
              spaceId,
              hostSessionId,
              peerId,
              peerKey,
              connectionBinding: binding,
              checkSessionId: cur.fileStatusCheckSessionId,
              accessGeneration: cur.fileStatusGeneration,
              reports: frame.reports,
            });
          } catch {
            fileStatusMetricsState.rejectedReports += 1;
            return;
          }
          if (closed) return;
          applyBackendMetrics(delta.metrics);
          if (delta.changedEntries.length > 0 || delta.removedItemIds.length > 0) {
            broadcastFileStatusDelta(
              delta.accessGeneration,
              delta.changedEntries,
              delta.removedItemIds,
            );
          }
        });
        return;
      }
      if (type === FILE_STATUS_TYPES.INVALIDATE) {
        const frame = decodeInvalidateFrame(data, Math.min(FILE_STATUS_LIMITS.maxInvalidateFrameBytes, Math.max(ch.fileStatusMaxFrameBytes, 1)));
        if (!frame || frame.space_id !== spaceId) {
          fileStatusMetricsState.rejectedReports += 1;
          return;
        }
        await enqueueFileStatusMutation(async () => {
          const cur = channels.get(peerId);
          if (closed || !active() || !cur || cur.binding !== binding || !cur.fileStatusSubscribed ||
              !cur.fileStatusCheckSessionId || cur.fileStatusGeneration !== frame.access_generation ||
              cur.fileStatusCheckSessionId !== frame.check_session_id || !fileStatusPolicy) {
            fileStatusMetricsState.rejectedReports += 1;
            return;
          }
          let delta: FileStatusDeltaResult;
          try {
            delta = await fileStatusPolicy.invalidate({
              spaceId,
              hostSessionId,
              peerId,
              peerKey,
              connectionBinding: binding,
              checkSessionId: cur.fileStatusCheckSessionId,
              accessGeneration: cur.fileStatusGeneration,
              items: frame.items,
            });
          } catch {
            fileStatusMetricsState.rejectedReports += 1;
            return stop();
          }
          if (closed) return;
          applyBackendMetrics(delta.metrics);
          if (delta.changedEntries.length > 0 || delta.removedItemIds.length > 0) {
            broadcastFileStatusDelta(
              delta.accessGeneration,
              delta.changedEntries,
              delta.removedItemIds,
            );
          }
        });
        return;
      }
    }
    dc.onmessage = ({ data }) => {
      if (!active()) return;
      if (!verified || !(data instanceof ArrayBuffer)) return stop();
      // Route SPACE_FILE_STATUS_* frames BEFORE the 4 KiB / 16-frame catalog guard
      // so 32 KiB report batches never close the channel or stall catalog/drag frames.
      const fileStatusType = peekFileStatusMessageType(data, FILE_STATUS_LIMITS.maxFrameBytes);
      let transfer: Record<string, unknown> | null = null;
      if (fileStatusType === null) {
        try { transfer = readTransfer(data); } catch { return stop(); }
      }
      if (fileStatusType !== null || transfer) {
        const ch = channels.get(peerId);
        // A lost invalidation could leave a replaced original marked available.
        if (ch && ch.fileStatusQueuedFrames >= 128 && (transfer || fileStatusType === FILE_STATUS_TYPES.INVALIDATE)) {
          fileStatusMetricsState.rejectedReports += 1;
          return stop();
        }
        if (!ch || !fileStatusEnabled || ch.fileStatusQueuedFrames >= 128) {
          if (fileStatusType === FILE_STATUS_TYPES.REPORT || fileStatusType === FILE_STATUS_TYPES.INVALIDATE) {
            fileStatusMetricsState.rejectedReports += 1;
          }
          return;
        }
        ch.fileStatusQueuedFrames += 1;
        ch.fileStatusChain = ch.fileStatusChain
          .then(() => transfer ? processTransfer(peerId, ch, transfer) : processFileStatusFrame(fileStatusType!, data))
          .catch(() => {})
          .finally(() => {
            const cur = channels.get(peerId);
            if (cur && cur.binding === binding && cur.fileStatusQueuedFrames > 0) {
              cur.fileStatusQueuedFrames -= 1;
            }
          });
        return ch.fileStatusChain;
      }
      if (data.byteLength > 4096 || queued >= 16) return stop();
      // A move and a resync may cross in flight. Preserve wire ordering while
      // bounding the number of outstanding frames per connection.
      queued++;
      commands = commands.then(() => processFrame(data)).catch(stop).finally(() => { queued--; });
      return commands;
    };
    queue = pc.createOffer().then(async offer => {
      if (!active()) return;
      await pc.setLocalDescription(offer);
      if (!active()) return;
      const sdp = pc.localDescription?.sdp;
      if (!sdp || relay.test(sdp)) return stop();
      signal.offer(peerId, sdp);
    }).catch(stop);
  }

  async function beginOrganizerDrag(request: {
    targetKind: 'card' | 'zone';
    targetId: string;
    revision: string;
    zoneId?: string;
    zoneRevision?: string;
  }): Promise<string | null> {
    if (closed || !organizerDragEnabled) return null;
    if (request.targetKind !== 'card' && request.targetKind !== 'zone') return null;
    if (!isOpId(request.targetId) || !isRevision(request.revision)) return null;
    if (request.targetKind === 'zone') {
      if (request.zoneId !== undefined || request.zoneRevision !== undefined || request.revision === '0') {
        return null;
      }
    } else if ((request.zoneId !== undefined) !== (request.zoneRevision !== undefined)) {
      return null;
    } else if (request.zoneId !== undefined && (!isOpId(request.zoneId) || !isRevision(request.zoneRevision) || request.zoneRevision === '0')) {
      return null;
    }
    const requestedTarget: DragTarget = request.targetKind === 'zone'
      ? { kind: 'zone', id: request.targetId, parent: '' }
      : { kind: 'card', id: request.targetId, parent: request.zoneId ?? '' };
    let grantedToken: string | null = null;
    await enqueueMutation(async () => {
      if (closed) return;
      expireDrags(dragNow());
      let info: OrganizerDragTargetInfo;
      try {
        info = await dragPolicy!.organizerTarget!({
          spaceId,
          targetKind: request.targetKind,
          targetId: request.targetId,
          revision: request.revision,
          ...(request.zoneId !== undefined ? { zoneId: request.zoneId, zoneRevision: request.zoneRevision } : {}),
        });
      } catch {
        if (organizerDeviceId) dragEvent('denied', requestedTarget, organizerDeviceId, 0, organizerBinding);
        return;
      }
      if (closed) return;
      if (typeof info.organizerDeviceId === 'string' && info.organizerDeviceId.length > 0) {
        organizerDeviceId = info.organizerDeviceId;
      }
      if (info.expiresAtMs !== null) updateDragRoomExpiry(info.expiresAtMs);
      if (isRevision(info.generation)) updateDragGeneration(info.generation);
      const now = dragNow();
      const metadataMatches =
        info.targetKind === requestedTarget.kind &&
        info.targetId === requestedTarget.id &&
        (info.zoneId ?? '') === requestedTarget.parent;
      const allowed = info.allowed === true &&
        metadataMatches &&
        typeof info.organizerDeviceId === 'string' && info.organizerDeviceId.length > 0 &&
        typeof info.version === 'string' && info.version.length > 0 &&
        isRevision(info.generation) &&
        BigInt(info.generation) === activeDragGeneration &&
        (info.expiresAtMs === null || Date.now() < info.expiresAtMs) &&
        (dragRoomExpiry === undefined || now < dragRoomExpiry);
      const res = dragHost.begin(
        organizerBinding,
        allowed,
        requestedTarget,
        info.version,
        now,
      );
      for (const exp of res.expired) releaseDrag(exp);
      const peerId = info.organizerDeviceId || organizerDeviceId || '';
      if (res.value && peerId) {
        organizerDeviceId = peerId;
        organizerDragGeneration = info.generation;
        bindingPeers.set(organizerBinding, peerId);
        recordToken(res.value.token);
        dragEvent('granted', res.value.target, peerId, res.value.token);
        grantedToken = String(res.value.token);
      } else if (peerId) {
        dragEvent('denied', requestedTarget, peerId, 0, organizerBinding);
      }
      scheduleDragTimer();
    });
    return grantedToken;
  }

  function previewOrganizerDrag(token: string, x: number, y: number): boolean {
    if (closed || !organizerDragEnabled || !isDragToken(token)) return false;
    if (!isWorldCoord(x) || !isWorldCoord(y)) return false;
    const nx = normalizeZero(x);
    const ny = normalizeZero(y);
    const now = dragNow();
    if (dragRoomExpiry !== undefined && now >= dragRoomExpiry) {
      expireDrags(now);
      return false;
    }
    const current = dragHost.lease(organizerBinding);
    if (!current || String(current.token) !== token) return false;
    if (organizerLastPreview !== undefined && now < organizerLastPreview + 50n) return false;
    if (current.seq >= Number.MAX_SAFE_INTEGER) return false;
    const nextSeq = current.seq + 1;
    const updated = dragHost.preview(organizerBinding, current.token, nextSeq, nx, ny, now);
    if (!updated) return false;
    organizerLastPreview = now;
    const peerId = bindingPeers.get(organizerBinding) ?? organizerDeviceId ?? '';
    if (peerId) {
      emitLocalDrag('preview', updated.target, peerId, token, { x: nx, y: ny });
    }
    const extended = isExtendedTarget(updated.target);
    const relayBytes = utf8Encode(JSON.stringify({
      type: 'SPACE_DRAG_PREVIEW',
      token,
      seq: String(nextSeq),
      x: String(nx),
      y: String(ny),
    }));
    if (relayBytes.byteLength <= 1024) {
      for (const ch of channels.values()) {
        if (!ch.dragSubscribed || (extended && !ch.zoneDragSubscribed) || !ch.completed ||
            ch.sentGeneration === undefined || activeDragGeneration === undefined ||
            BigInt(ch.sentGeneration) !== activeDragGeneration) {
          continue;
        }
        ch.cursor?.sendUnordered(relayBytes);
      }
    }
    scheduleDragTimer();
    return true;
  }

  function cancelOrganizerDrag(token: string): boolean {
    if (closed || !isDragToken(token)) return false;
    expireDrags(dragNow());
    const current = dragHost.lease(organizerBinding);
    if (!current || String(current.token) !== token) return false;
    for (const grant of dragHost.cancel(organizerBinding)) releaseDrag(grant);
    scheduleDragTimer();
    return true;
  }

  async function finishOrganizerDrag(request: {
    token: string;
    targetKind: 'card' | 'zone';
    targetId: string;
    revision: string;
    zoneId?: string;
    zoneRevision?: string;
    x: number;
    y: number;
  }): Promise<OrganizerDragFinishResult> {
    if (closed || !organizerDragEnabled || !isDragToken(request.token)) {
      return { status: 'denied' };
    }
    if (request.targetKind !== 'card' && request.targetKind !== 'zone') {
      return { status: 'denied' };
    }
    if (!isOpId(request.targetId) || !isRevision(request.revision)) {
      return { status: 'denied' };
    }
    if (!isWorldCoord(request.x) || !isWorldCoord(request.y)) {
      return { status: 'denied' };
    }
    let version: string;
    let target: DragTarget;
    if (request.targetKind === 'zone') {
      if (request.zoneId !== undefined || request.zoneRevision !== undefined || request.revision === '0') {
        return { status: 'denied' };
      }
      version = request.revision;
      target = { kind: 'zone', id: request.targetId, parent: '' };
    } else if ((request.zoneId !== undefined) !== (request.zoneRevision !== undefined)) {
      return { status: 'denied' };
    } else if (request.zoneId !== undefined) {
      if (!isOpId(request.zoneId) || !isRevision(request.zoneRevision) || request.zoneRevision === '0') {
        return { status: 'denied' };
      }
      version = `${request.revision}:${request.zoneRevision}`;
      target = { kind: 'card', id: request.targetId, parent: request.zoneId };
    } else {
      version = request.revision;
      target = { kind: 'card', id: request.targetId, parent: '' };
    }
    const nx = normalizeZero(request.x);
    const ny = normalizeZero(request.y);
    let outcome: OrganizerDragFinishResult = { status: 'denied' };
    await enqueueMutation(async () => {
      if (closed) return;
      const now = dragNow();
      expireDrags(now);
      const expectedGeneration = organizerDragGeneration;
      const fin = dragHost.finish(organizerBinding, Number(request.token), target, version, nx, ny, now);
      if (fin.released) {
        releaseDrag(fin.released);
        scheduleDragTimer();
      }
      if (!fin.value || !expectedGeneration || activeDragGeneration === undefined ||
          BigInt(expectedGeneration) !== activeDragGeneration) {
        outcome = { status: 'denied' };
        return;
      }
      let raw: string;
      try {
        raw = await dragPolicy!.organizerCommit!({
          spaceId,
          targetKind: target.kind,
          targetId: target.id,
          expectedVersion: version,
          expectedGeneration,
          ...(target.kind === 'card' && target.parent !== '' ? { zoneId: target.parent } : {}),
          x: nx,
          y: ny,
        });
      } catch {
        outcome = { status: 'denied' };
        return;
      }
      let parsed: Record<string, unknown> | undefined;
      try { parsed = JSON.parse(raw) as Record<string, unknown>; } catch { parsed = undefined; }
      if (parsed?.status === 'applied' && isRevision(parsed.revision)) {
        outcome = { status: 'applied', revision: parsed.revision };
        if (notifyCatalogChangedInternal(parsed.revision)) {
          try { onCatalogChanged?.(parsed.revision); } catch {}
        }
      } else if (parsed?.status === 'conflict' && isRevision(parsed.revision)) {
        outcome = { status: 'conflict', revision: parsed.revision };
      } else {
        outcome = { status: 'denied' };
      }
    });
    return outcome;
  }

  function activeDrags(): HostActiveDrag[] {
    const now = dragNow();
    if (dragRoomExpiry !== undefined && now >= dragRoomExpiry) return [];
    const result: HostActiveDrag[] = [];
    for (const grant of dragHost.activeLeases()) {
      if (now >= grant.deadline) continue;
      const peerId = bindingPeers.get(grant.binding) ?? (grant.binding === organizerBinding ? organizerDeviceId : undefined);
      if (!peerId) continue;
      const row: HostActiveDrag = {
        targetKind: grant.target.kind,
        targetId: grant.target.id,
        peerId,
        token: String(grant.token),
        preview: grant.preview ? { x: grant.preview.x, y: grant.preview.y } : null,
      };
      if (grant.target.kind === 'card' && grant.target.parent !== '') {
        row.zoneId = grant.target.parent;
      }
      result.push(row);
    }
    return result;
  }

  function displayZonePosition(zone: { zone_id: string; board_x: number; board_y: number }): HostDragDisplayPosition | null {
    if (!isOpId(zone.zone_id) || !Number.isFinite(zone.board_x) || !Number.isFinite(zone.board_y)) return null;
    const now = dragNow();
    if (dragRoomExpiry === undefined || now < dragRoomExpiry) {
      for (const grant of dragHost.activeLeases()) {
        if (now >= grant.deadline) continue;
        if (grant.target.kind === 'zone' && grant.target.id === zone.zone_id) {
          const peerId = bindingPeers.get(grant.binding) ?? (grant.binding === organizerBinding ? organizerDeviceId : null) ?? null;
          return {
            x: grant.preview ? grant.preview.x : zone.board_x,
            y: grant.preview ? grant.preview.y : zone.board_y,
            dragging: true,
            token: String(grant.token),
            peerId,
          };
        }
      }
    }
    return { x: zone.board_x, y: zone.board_y, dragging: false, token: null, peerId: null };
  }

  function displayPosition(
    item: { item_id: string; zone_id?: string | null; board_x: number; board_y: number },
    parentZone?: { zone_id: string; board_x: number; board_y: number } | null,
  ): HostDragDisplayPosition | null {
    if (!isOpId(item.item_id) || !Number.isFinite(item.board_x) || !Number.isFinite(item.board_y)) return null;
    const parent = item.zone_id ?? '';
    const now = dragNow();
    if (dragRoomExpiry === undefined || now < dragRoomExpiry) {
      for (const grant of dragHost.activeLeases()) {
        if (now >= grant.deadline) continue;
        if (grant.target.kind === 'card' && grant.target.id === item.item_id && grant.target.parent === parent) {
          const peerId = bindingPeers.get(grant.binding) ?? (grant.binding === organizerBinding ? organizerDeviceId : null) ?? null;
          return {
            x: grant.preview ? grant.preview.x : item.board_x,
            y: grant.preview ? grant.preview.y : item.board_y,
            dragging: true,
            token: String(grant.token),
            peerId,
          };
        }
      }
      if (parent !== '' && parentZone && parentZone.zone_id === parent &&
          Number.isFinite(parentZone.board_x) && Number.isFinite(parentZone.board_y)) {
        for (const grant of dragHost.activeLeases()) {
          if (now >= grant.deadline) continue;
          if (grant.target.kind === 'zone' && grant.target.id === parent && grant.preview) {
            const derived = childDisplayPosition(
              { x: item.board_x, y: item.board_y },
              { x: parentZone.board_x, y: parentZone.board_y },
              grant.preview,
            );
            const peerId = bindingPeers.get(grant.binding) ?? (grant.binding === organizerBinding ? organizerDeviceId : null) ?? null;
            return {
              x: derived.x,
              y: derived.y,
              dragging: true,
              token: String(grant.token),
              peerId,
            };
          }
        }
      }
    }
    return { x: item.board_x, y: item.board_y, dragging: false, token: null, peerId: null };
  }

  function close() {
    closed = true;
    downloads.close();
    pendingTransfers.clear();
    for (const slot of [...transfers.values()]) retire(slot, 'disconnected');
    clearDragTimer();
    recordToken(dragHost.lastToken);
    for (const grant of dragHost.clear()) releaseDrag(grant);
    organizerLastPreview = undefined;
    organizerDragGeneration = undefined;
    if (fileStatusEnabled) {
      const hadEntries = lastPublicFileStatuses.size > 0 || fileStatusOpened;
      lastPublicFileStatuses.clear();
      fileStatusGeneration = undefined;
      fileStatusOpened = false;
      if (hadEntries) emitFileStatusEvent({ type: 'cleared', reason: 'organizer_offline' });
      try {
        void Promise.resolve(fileStatusPolicy!.closeSession({ spaceId, hostSessionId })).catch(() => {});
      } catch {}
    }
    cursors.close();
    iceServers = undefined;
    for (const id of [...channels.keys()]) remove(id);
  }
  function handle(event: SpaceHostEvent) {
    switch (event.type) {
      case 'ready':
        iceServers = event.iceServers.length ? validateStunOnlyIceServers(event.iceServers) : [];
        if (fileStatusEnabled && !closed) {
          void runOrganizerReverifyInternal();
        }
        break;
      case 'admitted': start(event.peerId, event.publicKeyB64); break;
      case 'answer': case 'ice': channels.get(event.peerId)?.receive(event); break;
      case 'left': remove(event.peerId); break;
      case 'ended': close(); break;
    }
  }
  function fileStatus(itemId: string): SpaceLiveFileStatus | null {
    if (closed || !fileStatusEnabled) return null;
    const entry = lastPublicFileStatuses.get(itemId);
    return entry ? toLiveFileStatus(entry) : null;
  }
  function allFileStatuses(): Record<string, SpaceLiveFileStatus> {
    const out: Record<string, SpaceLiveFileStatus> = Object.create(null);
    if (closed || !fileStatusEnabled) return out;
    for (const [itemId, entry] of lastPublicFileStatuses.entries()) {
      const live = toLiveFileStatus(entry);
      if (live) out[itemId] = live;
    }
    return out;
  }
  function fileStatusMetrics(): SpaceFileStatusHostMetrics {
    return { ...fileStatusMetricsState };
  }
  return {
    handle,
    close,
    remove,
    notifyCatalogChanged,
    publishCursor: cursors.publishCursor,
    hideCursor: cursors.hideCursor,
    beginOrganizerDrag,
    previewOrganizerDrag,
    cancelOrganizerDrag,
    finishOrganizerDrag,
    activeDrags,
    displayPosition,
    displayZonePosition,
    fileStatus,
    allFileStatuses,
    fileStatusMetrics,
    ...downloads.api, requestTransfer, cancelTransfer, activeTransferGrants, readyTransferIds,
    reverifyOrganizerFiles,
    invalidateOrganizerBinding,
    lastDragToken: () => dragHost.lastToken,
  };
}
