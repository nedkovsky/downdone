import { trackSpaceActivity } from './spaceDownloads.ts';
import { createTransferGuest, type Chunk, type DownloadAPI, type DownloadSnapshot } from '../../../../../Server/signaling/public/assets/space-transfer.js';
import type { DirectGrant } from '../../../../../Server/signaling/public/assets/space-direct.js';
import { base64UrlEncode } from './crypto.ts';
import { connectCursorGuest, type CursorEvent } from '../../../../../Server/signaling/public/assets/space-cursor.js';
import { createCatalogReader, type SpaceCatalog } from '../../../../../Server/signaling/public/assets/space-catalog.js';
import {
  createDragGuest,
  isDragEventFrame,
  isDragPreviewFrame,
  type DragActiveSnapshot,
  type DragClock,
  type DragDisplayPosition,
  type DragGuestEvent,
} from '../../../../../Server/signaling/public/assets/space-drag.js';
import {
  createFileStatusGuest,
  FILE_STATUS_LIMITS,
  packInvalidateFrames,
  packReportFrames,
  runBoundedVerifications,
  type FileStatusReportItem,
  type SpaceFileAvailabilityReason,
  type SpaceFileStatusEvent,
  type SpaceLiveFileStatus,
} from '../../../../../Server/signaling/public/assets/space-file-status.js';
import { canMoveCard, isDragToken, joinSpaceGuest } from './spaceGuest.ts';
import type {
  PreparedSpaceZoneCommand,
  SpaceBoardPosition,
  SpaceCanvasPoint,
  SpaceGuestEvent,
  SpaceGuestIdentityMode,
  SpaceGuestNativeAuthAdapter,
  SpaceGuestTarget,
  SpaceZoneCommandInput,
  SpaceZoneDragFinishOptions,
} from './spaceGuest.ts';

export { canMoveCard } from './spaceGuest.ts';
export type SpaceCatalogZone = SpaceCatalog['zones'][number];
export type {
  DragActiveSnapshot,
  DragClock,
  DragDisplayPosition,
  DragGuestEvent,
  FileStatusReportItem,
  PreparedSpaceZoneCommand,
  SpaceBoardPosition,
  SpaceCanvasPoint,
  SpaceCatalog,
  SpaceFileAvailabilityReason,
  SpaceFileStatusEvent,
  SpaceGuestIdentityMode,
  SpaceGuestNativeAuthAdapter,
  SpaceGuestTarget,
  SpaceLiveFileStatus,
  SpaceZoneCommandInput,
  SpaceZoneDragFinishOptions,
};

export interface SpaceGuestVerifyItemRequest {
  item_id: string;
  content_version: string;
  size_bytes: number;
  check_sequence: string;
  item_revision?: string;
}

export interface SpaceGuestOwnerVerifier {
  /** Trusted local device ID provided by Rust (never from RTC/JS). */
  deviceId: string;
  /** When true, pass chunks of up to 128 items per `verifyOwnedFiles` call so Rust loads bindings once per batch. */
  batchVerification?: boolean;
  /** Returns privacy-safe binding fingerprints keyed by item_id (zero paths/volumes). */
  getBindingFingerprints(spaceId: string, itemIds: string[]): Promise<Record<string, string>>;
  /** Verifies local originals in Rust using trusted bindings (off main thread, capped at 4). */
  verifyOwnedFiles(params: {
    spaceId: string;
    accessGeneration: string;
    checkSessionId: string;
    items: SpaceGuestVerifyItemRequest[];
    signal: AbortSignal;
  }): Promise<FileStatusReportItem[]>;
}

interface DirectGrantSession {
  guestSessionId: string;
  spaceId: string;
  grant: DirectGrant;
}

export interface SpaceGuestNativeAdapter extends SpaceGuestNativeAuthAdapter {
  signDirect?(params: DirectGrantSession & { kind: string; payload: string; mid: string | null }): Promise<string>;
  readDirectChunk?(params: DirectGrantSession & { peerDeviceId: string; offset: number }): Promise<Chunk>;
  redeemDirect?(params: DirectGrantSession & { peerDeviceId: string }): Promise<void>;
  createOwnerVerifier(params: { guestSessionId: string; deviceId: string }): SpaceGuestOwnerVerifier;
}

export function createTauriSpaceGuestOwnerVerifier(
  deviceId: string,
  invokeFn: <T>(command: string, args?: Record<string, unknown>) => Promise<T>,
  guestSessionId?: string,
): SpaceGuestOwnerVerifier {
  return {
    deviceId,
    batchVerification: true,
    async getBindingFingerprints(spaceId, itemIds) {
      if (itemIds.length === 0) return {};
      return invokeFn<Record<string, string>>('spaces_guest_binding_fingerprints', {
        ...(guestSessionId !== undefined ? { guestSessionId } : {}),
        spaceId,
        itemIds,
      });
    },
    async verifyOwnedFiles({ spaceId, accessGeneration, checkSessionId, items }) {
      if (items.length === 0) return [];
      return invokeFn<FileStatusReportItem[]>('spaces_guest_verify_owned_files', {
        ...(guestSessionId !== undefined ? { guestSessionId } : {}),
        spaceId,
        accessGeneration,
        checkSessionId,
        items,
      });
    },
  };
}

export function createTauriSpaceGuestAdapter(
  invokeFn: <T>(command: string, args?: Record<string, unknown>) => Promise<T>,
): SpaceGuestNativeAdapter {
  return {
    beginSession: request => invokeFn('spaces_guest_session_begin', { request }),
    signDirect: params => invokeFn('spaces_direct_sign', { ...params }),
    readDirectChunk: params => invokeFn('spaces_direct_read_chunk', { ...params }),
    redeemDirect: params => invokeFn('spaces_direct_redeem', { ...params }),
    signJoin: request => invokeFn('spaces_guest_sign_join', { request }),
    confirmAdmission: request => invokeFn('spaces_guest_confirm_admission', { request }),
    signAnswer: request => invokeFn('spaces_guest_sign_answer', { request }),
    signMove: request => invokeFn('spaces_guest_sign_move', { request }),
    signZoneCommand: request => invokeFn('spaces_guest_sign_zone_command', { request }),
    bindFileStatusSession: request => invokeFn('spaces_guest_bind_file_status_session', { request }),
    endSession: ({ guestSessionId, reason }) => invokeFn('spaces_guest_session_end', { guestSessionId, reason }),
    createOwnerVerifier: ({ guestSessionId, deviceId }) =>
      createTauriSpaceGuestOwnerVerifier(deviceId, invokeFn, guestSessionId),
  };
}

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
  onDownload?: (snapshot: DownloadSnapshot) => void;
  zoneTimeoutMs?: number;
  zoneSyncFallbackMs?: number;
  moveTimeoutMs?: number;
  dragClock?: DragClock;
  ownerVerifier?: SpaceGuestOwnerVerifier;
  nativeGuest?: SpaceGuestNativeAdapter;
  identityMode?: SpaceGuestIdentityMode;
  expectedOrganizer?: { deviceId: string; publicKeyB64: string };
  maxConcurrentVerifications?: number;
  debugDisableFileStatusSubscription?: boolean;
}
export type GuestChannelEvent =
  | { type: 'checking' | 'waitingForApproval' }
  | { type: 'admitted'; role: 'member' | 'viewer' }
  | { type: 'catalog'; catalog: SpaceCatalog }
  | { type: 'cursor'; cursor: CursorEvent }
  | { type: 'drag'; drag: DragGuestEvent }
  | { type: 'fileStatus'; event: SpaceFileStatusEvent }
  | { type: 'moveResult'; id: string; status: MoveStatus | 'timeout' }
  | { type: 'zoneResult'; id: string; status: SpaceZoneCommandStatus | 'timeout' | 'unknown'; revision?: string; synced: boolean }
  | { type: 'ended'; code: string };

const utf8 = new TextEncoder();
const UINT64_RE = /^(0|[1-9]\d{0,19})$/;
const VALID_STATUSES = new Set<SpaceZoneCommandStatus>(['applied', 'duplicate', 'conflict', 'denied']);

function isUint64(value: unknown): value is string {
  return typeof value === 'string' && UINT64_RE.test(value) && BigInt(value) <= 18446744073709551615n;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isIdentifier(value: unknown): value is string {
  return typeof value === 'string' && value.length > 0 &&
    !/[|\x00-\x1f\x7f]/.test(value) && utf8.encode(value).byteLength <= 128;
}

function isNonBlankIdentifier(value: unknown): value is string {
  return isIdentifier(value) && value.trim().length > 0;
}

function isValidGeometry(row: Record<string, unknown>): boolean {
  return typeof row.board_x === 'number' && Number.isFinite(row.board_x) &&
    typeof row.board_y === 'number' && Number.isFinite(row.board_y) &&
    typeof row.board_width === 'number' && Number.isFinite(row.board_width) && row.board_width > 0 &&
    typeof row.board_height === 'number' && Number.isFinite(row.board_height) && row.board_height > 0 &&
    typeof row.board_z_index === 'number' && Number.isSafeInteger(row.board_z_index);
}

function supportsZoneDragCatalog(catalog: SpaceCatalog | undefined): catalog is SpaceCatalog {
  return !!catalog &&
    catalog.catalog_version === 2 &&
    catalog.zone_commands_version === 1 &&
    catalog.cursor_version === 1 &&
    catalog.drag_version === 1 &&
    catalog.zone_drag_version === 1;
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

function mapEndCodeToAvailabilityReason(code: string): SpaceFileAvailabilityReason {
  switch (code) {
    case 'SPACE_ACCESS_DENIED': return 'requester_access_denied';
    case 'SPACE_PAUSED': return 'space_paused';
    case 'SPACE_EXPIRED': return 'space_expired';
    case 'SPACE_CLOSED': return 'space_closed';
    default: return 'organizer_offline';
  }
}

const SHA256_LOWER_RE = /^[0-9a-f]{64}$/;
const relay = /\btyp\s+relay\b/i;

/** One admitted organizer, one reliable ordered catalog channel. No UI or disk persistence. */
export function connectSpaceGuest(
  target: SpaceGuestTarget, name: string, pin: string, notify: (event: GuestChannelEvent) => void,
  createPeer = (config: RTCConfiguration) => new RTCPeerConnection(config),
  openSocket?: (url: string) => WebSocket,
  options?: SpaceGuestOptions,
) {
  const zoneTimeoutMs = options?.zoneTimeoutMs ?? 10000;
  const zoneSyncFallbackMs = options?.zoneSyncFallbackMs ?? 50;
  const moveTimeoutMs = options?.moveTimeoutMs ?? 10000;
  const nativeGuest = options?.nativeGuest;
  let activeOwnerVerifier: SpaceGuestOwnerVerifier | undefined =
    nativeGuest ? undefined : options?.ownerVerifier;
  let activeTrustedSession: { guestSessionId: string; route: 'trusted_enroll' | 'trusted_resume' } | undefined;
  let boundFileStatusSession: { accessGeneration: string; checkSessionId: string } | undefined;
  const maxConcurrentVerifications = Math.max(
    1,
    Math.min(
      FILE_STATUS_LIMITS.maxConcurrentOwnerVerifications,
      options?.maxConcurrentVerifications ?? FILE_STATUS_LIMITS.maxConcurrentOwnerVerifications,
    ),
  );
  let pc: RTCPeerConnection | undefined;
  let channel: RTCDataChannel | undefined;
  let cursors: ReturnType<typeof connectCursorGuest> | undefined;
  let drags: ReturnType<typeof createDragGuest> | undefined;
  let transfers: ReturnType<typeof createTransferGuest> | undefined;
  let fileStatuses: ReturnType<typeof createFileStatusGuest> | undefined;
  let reader: ReturnType<typeof catalogReader> | undefined;
  let latestCatalog: SpaceCatalog | undefined;
  let admittedDeviceId: string | undefined;
  let ownerCheckSeqByItem = new Map<string, bigint>();
  let ownerCheckEpochByItem = new Map<string, number>();
  let ownerInFlightItems = new Set<string>();
  let ownerCheckControllers = new Set<AbortController>();
  let timer: ReturnType<typeof setTimeout> | undefined;
  let role: 'member' | 'viewer' = 'viewer';
  let signing = false;
  let zoneSigning = false;
  let latestRevision = -1n;
  let epoch = 0;
  // A downgrade followed by an upgrade can restore identical capabilities
  // while an async signature still belongs to the previous subscription.
  let dragSubscriptionEpoch = 0;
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
  const signal = joinSpaceGuest(target, name, pin, handle, openSocket, {
    ...(nativeGuest ? { nativeAuth: nativeGuest } : {}),
    ...(options?.identityMode ? { identityMode: options.identityMode } : {}),
    ...(options?.expectedOrganizer ? { expectedOrganizer: options.expectedOrganizer } : {}),
  });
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
  function cancelOwnedVerifications(resetCounters: boolean) {
    const active = [...ownerCheckControllers];
    ownerCheckControllers.clear();
    for (const ctrl of active) {
      try { ctrl.abort(); } catch {}
    }
    ownerInFlightItems.clear();
    if (resetCounters) {
      ownerCheckSeqByItem.clear();
      ownerCheckEpochByItem.clear();
    }
  }
  function negotiatedFileStatusMaxBytes(cap: number): number {
    const raw = pc?.sctp?.maxMessageSize;
    const sctp = typeof raw === 'number' && Number.isFinite(raw) && raw > 0 ? Math.floor(raw) : cap;
    return Math.min(cap, sctp);
  }
  function ownedCatalogItems(filterIds?: Set<string>) {
    if (!activeOwnerVerifier || !admittedDeviceId || admittedDeviceId !== activeOwnerVerifier.deviceId || !latestCatalog) {
      return [];
    }
    const out: Array<{ item_id: string; size_bytes: number; item_revision?: string }> = [];
    for (const row of latestCatalog.items) {
      if (!row || row.deleted || row.kind !== 'file' || row.author_device_id !== activeOwnerVerifier.deviceId) {
        continue;
      }
      if (filterIds && !filterIds.has(row.item_id)) continue;
      const rawSize = row.file_size_bytes;
      const sizeBytes = typeof rawSize === 'number' && Number.isSafeInteger(rawSize) && rawSize >= 0 ? rawSize : 0;
      out.push({
        item_id: row.item_id,
        size_bytes: sizeBytes,
        ...(typeof row.item_revision === 'string' ? { item_revision: row.item_revision } : {}),
      });
    }
    return out;
  }
  function isFileStatusSessionBound(generation: string, checkSessionId: string): boolean {
    if (!activeTrustedSession || !nativeGuest?.bindFileStatusSession) return true;
    return boundFileStatusSession?.accessGeneration === generation &&
      boundFileStatusSession?.checkSessionId === checkSessionId;
  }
  function scheduleOwnedFileVerificationIfNeeded(limitTo?: Set<string>) {
    if (ended || !activeOwnerVerifier || !admittedDeviceId || admittedDeviceId !== activeOwnerVerifier.deviceId) return;
    const fs = fileStatuses;
    if (!fs || !fs.subscribed()) return;
    const generation = fs.activeGeneration();
    const checkSessionId = fs.currentCheckSessionId();
    if (!generation || !checkSessionId || !latestCatalog || latestCatalog.file_status_version !== 1) return;
    if (!isFileStatusSessionBound(generation, checkSessionId)) return;
    const owned = ownedCatalogItems(limitTo);
    const jobs: Array<{ item_id: string; content_version: string; size_bytes: number; check_sequence: string; item_revision?: string; epoch: number }> = [];
    for (const item of owned) {
      if (ownerInFlightItems.has(item.item_id)) continue;
      const status = fs.fileStatus(item.item_id);
      if (!status || status.verificationState !== 'pending' || !status.contentVersion) continue;
      const nextSeq = (ownerCheckSeqByItem.get(item.item_id) ?? 0n) + 1n;
      ownerCheckSeqByItem.set(item.item_id, nextSeq);
      const nextEpoch = (ownerCheckEpochByItem.get(item.item_id) ?? 0) + 1;
      ownerCheckEpochByItem.set(item.item_id, nextEpoch);
      jobs.push({
        item_id: item.item_id,
        content_version: status.contentVersion,
        size_bytes: item.size_bytes,
        check_sequence: nextSeq.toString(),
        ...(item.item_revision !== undefined ? { item_revision: item.item_revision } : {}),
        epoch: nextEpoch,
      });
    }
    if (jobs.length === 0) return;
    launchOwnedVerification(jobs, generation, checkSessionId);
  }
  function launchOwnedVerification(
    jobs: Array<{ item_id: string; content_version: string; size_bytes: number; check_sequence: string; item_revision?: string; epoch: number }>,
    generation: string,
    checkSessionId: string,
  ) {
    const startChannel = channel;
    const startFs = fileStatuses;
    const startEpoch = epoch;
    const verifier = activeOwnerVerifier;
    if (ended || !verifier || !startChannel || startChannel.readyState !== 'open' || !startFs) return;
    const controller = new AbortController();
    ownerCheckControllers.add(controller);
    const jobIds = jobs.map(j => j.item_id);
    for (const j of jobs) ownerInFlightItems.add(j.item_id);

    const isStillCurrent = () =>
      !ended &&
      !controller.signal.aborted &&
      epoch === startEpoch &&
      activeOwnerVerifier === verifier &&
      channel === startChannel &&
      startChannel.readyState === 'open' &&
      fileStatuses === startFs &&
      startFs.activeGeneration() === generation &&
      startFs.currentCheckSessionId() === checkSessionId &&
      isFileStatusSessionBound(generation, checkSessionId);

    const BATCH_CHUNK_SIZE = 128;
    const loadFingerprintsChunked = async (ids: string[]): Promise<Record<string, string>> => {
      const merged: Record<string, string> = {};
      for (let offset = 0; offset < ids.length; offset += BATCH_CHUNK_SIZE) {
        const chunk = ids.slice(offset, offset + BATCH_CHUNK_SIZE);
        const partial = await verifier.getBindingFingerprints(signal.spaceId, chunk);
        if (!partial || typeof partial !== 'object') {
          throw new Error('Invalid fingerprint response');
        }
        for (const [k, v] of Object.entries(partial)) {
          if (typeof v === 'string' && SHA256_LOWER_RE.test(v)) {
            merged[k] = v;
          }
        }
      }
      return merged;
    };

    void (async () => {
      try {
        // Fail closed on fingerprint read error: never synthesize `{}` or compare `null === null`.
        let initialFps: Record<string, string>;
        try {
          initialFps = await loadFingerprintsChunked(jobIds);
        } catch {
          return;
        }
        if (!isStillCurrent()) return;

        let batchResults: Array<{
          itemId: string;
          epoch: number;
          expectedFp: string | null;
          report: FileStatusReportItem;
        }>;
        if (verifier.batchVerification) {
          // Rust loads local bindings once per batch and caps concurrency internally to 4.
          batchResults = [];
          for (let offset = 0; offset < jobs.length; offset += BATCH_CHUNK_SIZE) {
            if (!isStillCurrent()) return;
            const chunk = jobs.slice(offset, offset + BATCH_CHUNK_SIZE);
            const items: SpaceGuestVerifyItemRequest[] = chunk.map(job => ({
              item_id: job.item_id,
              content_version: job.content_version,
              size_bytes: job.size_bytes,
              check_sequence: job.check_sequence,
              ...(job.item_revision !== undefined ? { item_revision: job.item_revision } : {}),
            }));
            let reports: FileStatusReportItem[];
            try {
              reports = await verifier.verifyOwnedFiles({
                spaceId: signal.spaceId,
                accessGeneration: generation,
                checkSessionId,
                items,
                signal: controller.signal,
              });
            } catch {
              return;
            }
            if (!isStillCurrent()) return;
            const byId = new Map<string, FileStatusReportItem>();
            for (const r of reports) {
              if (r && typeof r.item_id === 'string') byId.set(r.item_id, r);
            }
            for (const job of chunk) {
              const report = byId.get(job.item_id);
              if (!report) continue;
              batchResults.push({
                itemId: job.item_id,
                epoch: job.epoch,
                expectedFp: initialFps[job.item_id] ?? null,
                report,
              });
            }
          }
        } else {
          // Batch verify with concurrency <= 4 (off main thread inside Rust / async verifier).
          const rawResults = await runBoundedVerifications(
            jobs,
            maxConcurrentVerifications,
            async (job) => {
              const items: SpaceGuestVerifyItemRequest[] = [{
                item_id: job.item_id,
                content_version: job.content_version,
                size_bytes: job.size_bytes,
                check_sequence: job.check_sequence,
                ...(job.item_revision !== undefined ? { item_revision: job.item_revision } : {}),
              }];
              let reports: FileStatusReportItem[];
              try {
                reports = await verifier.verifyOwnedFiles({
                  spaceId: signal.spaceId,
                  accessGeneration: generation,
                  checkSessionId,
                  items,
                  signal: controller.signal,
                });
              } catch {
                return null;
              }
              const report = reports.find(r => r.item_id === job.item_id);
              if (!report) return null;
              return {
                itemId: job.item_id,
                epoch: job.epoch,
                expectedFp: initialFps[job.item_id] ?? null,
                report,
              };
            },
            controller.signal,
          );
          batchResults = rawResults.filter((r): r is NonNullable<typeof r> => r !== null);
        }
        if (!isStillCurrent() || batchResults.length === 0) return;

        // Re-read fingerprints AFTER await and fail closed on read error.
        let currentFps: Record<string, string>;
        try {
          currentFps = await loadFingerprintsChunked(jobIds);
        } catch {
          return;
        }
        if (!isStillCurrent()) return;

        const ownedIds = new Set(ownedCatalogItems().map(i => i.item_id));
        const reportsToSend: FileStatusReportItem[] = [];
        const retryIds = new Set<string>();
        for (const res of batchResults) {
          if (ownerCheckEpochByItem.get(res.itemId) !== res.epoch) continue;
          ownerInFlightItems.delete(res.itemId);
          if (!ownedIds.has(res.itemId)) continue;
          const live = startFs.fileStatus(res.itemId);
          if (!live) continue;
          if (live.contentVersion !== res.report.content_version) {
            if (live.verificationState === 'pending') retryIds.add(res.itemId);
            continue;
          }
          const nowFp = currentFps[res.itemId] ?? null;
          if (nowFp !== res.expectedFp) continue;
          if (res.report.health === 'available') {
            if (!nowFp || !SHA256_LOWER_RE.test(nowFp) ||
                res.report.binding_fingerprint !== nowFp) {
              continue;
            }
          }
          if (res.report.content_version) {
            reportsToSend.push(res.report);
          }
        }
        if (retryIds.size > 0) scheduleOwnedFileVerificationIfNeeded(retryIds);
        if (reportsToSend.length === 0) return;

        const maxFrame = negotiatedFileStatusMaxBytes(FILE_STATUS_LIMITS.maxFrameBytes);
        const frames = packReportFrames({
          spaceId: signal.spaceId,
          accessGeneration: generation,
          checkSessionId,
          reports: reportsToSend,
          maxFrameBytes: maxFrame,
        });
        if (!frames) return;
        for (const frame of frames) {
          if (!isStillCurrent()) return;
          try { startChannel.send(frame); } catch { break; }
        }
      } finally {
        ownerCheckControllers.delete(controller);
        for (const j of jobs) {
          if (ownerCheckEpochByItem.get(j.item_id) === j.epoch) {
            ownerInFlightItems.delete(j.item_id);
          }
        }
      }
    })();
  }
  function reverifyOwnedFiles(itemIds?: string[]): boolean {
    if (ended || !activeOwnerVerifier || !admittedDeviceId || admittedDeviceId !== activeOwnerVerifier.deviceId) {
      return false;
    }
    const fs = fileStatuses;
    const dc = channel;
    if (!fs || !fs.subscribed() || !dc || dc.readyState !== 'open' ||
        !latestCatalog || latestCatalog.file_status_version !== 1) {
      return false;
    }
    const generation = fs.activeGeneration();
    const checkSessionId = fs.currentCheckSessionId();
    if (!generation || !checkSessionId) return false;
    const filter = itemIds ? new Set(itemIds) : undefined;
    const owned = ownedCatalogItems(filter);
    if (owned.length === 0) return true;

    const invalidateItems: Array<{ item_id: string; min_check_sequence: string }> = [];
    const jobs: Array<{ item_id: string; content_version: string; size_bytes: number; check_sequence: string; item_revision?: string; epoch: number }> = [];
    for (const item of owned) {
      const nextSeq = (ownerCheckSeqByItem.get(item.item_id) ?? 0n) + 1n;
      ownerCheckSeqByItem.set(item.item_id, nextSeq);
      const nextEpoch = (ownerCheckEpochByItem.get(item.item_id) ?? 0) + 1;
      ownerCheckEpochByItem.set(item.item_id, nextEpoch);
      invalidateItems.push({ item_id: item.item_id, min_check_sequence: nextSeq.toString() });
      const live = fs.fileStatus(item.item_id);
      if (live?.contentVersion) {
        jobs.push({
          item_id: item.item_id,
          content_version: live.contentVersion,
          size_bytes: item.size_bytes,
          check_sequence: nextSeq.toString(),
          ...(item.item_revision !== undefined ? { item_revision: item.item_revision } : {}),
          epoch: nextEpoch,
        });
      }
    }
    const maxInv = negotiatedFileStatusMaxBytes(FILE_STATUS_LIMITS.maxInvalidateFrameBytes);
    const frames = packInvalidateFrames({
      spaceId: signal.spaceId,
      accessGeneration: generation,
      checkSessionId,
      items: invalidateItems,
      maxFrameBytes: maxInv,
    });
    if (!frames) {
      // Host must retire this session rather than advertise stale availability.
      end('CHANNEL_CLOSED');
      return false;
    }
    try {
      for (const frame of frames) dc.send(frame);
    } catch {
      end('CHANNEL_CLOSED');
      return false;
    }
    if (transfers) {
      const invalidated = new Set(invalidateItems.map(item => item.item_id));
      for (const grant of transfers.activeTransferGrants()) {
        if (grant.owner_device_id === admittedDeviceId && invalidated.has(grant.item_id)) {
          transfers.cancelTransfer(grant.transfer_id);
        }
      }
    }
    if (jobs.length > 0) {
      launchOwnedVerification(jobs, generation, checkSessionId);
    }
    return true;
  }
  function relinkOrUpdateLocalBinding(itemId: string): boolean {
    return reverifyOwnedFiles([itemId]);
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
    latestCatalog = undefined;
    cancelOwnedVerifications(true);
    transfers?.close();
    transfers = undefined;
    const activeFs = fileStatuses;
    fileStatuses = undefined;
    activeFs?.close(mapEndCodeToAvailabilityReason(code));
    // Close drags before cursors so active drags emit rollback events once.
    const activeDragsHandle = drags;
    drags = undefined;
    activeDragsHandle?.close();
    const activeCursors = cursors;
    cursors = undefined;
    activeCursors?.close();
    reader = undefined;
    const prevChannel = channel;
    channel = undefined;
    prevChannel?.close();
    const prevPeer = pc;
    pc = undefined;
    prevPeer?.close();
    activeOwnerVerifier = undefined;
    activeTrustedSession = undefined;
    boundFileStatusSession = undefined;
    signal.close(code);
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
      if (ended || channel !== dc || reader) return;
      fileStatuses = createFileStatusGuest({
        spaceId: signal.spaceId,
        current: () => !ended && channel === dc && dc.readyState === 'open',
        sendControl: frame => {
          if (ended || channel !== dc || dc.readyState !== 'open') return false;
          dc.send(frame);
          return true;
        },
        getMaxMessageSize: () => pc?.sctp?.maxMessageSize || FILE_STATUS_LIMITS.maxFrameBytes,
        disabled: options?.debugDisableFileStatusSubscription === true,
        onEvent: fsEvent => {
          if (ended) return;
          transfers?.reconcile();
          notify({ type: 'fileStatus', event: fsEvent });
        },
        onSession: (frame, changed) => {
          if (ended) return;
          if (changed) {
            cancelOwnedVerifications(true);
            if (activeTrustedSession) transfers?.configure(null);
            boundFileStatusSession = undefined;
          }
          const activeTrusted = activeTrustedSession;
          if (activeTrusted && nativeGuest?.bindFileStatusSession) {
            const startEpoch = epoch;
            const startDc = dc;
            const gen = frame.access_generation;
            const sessId = frame.check_session_id;
            void nativeGuest.bindFileStatusSession({
              guestSessionId: activeTrusted.guestSessionId,
              spaceId: signal.spaceId,
              accessGeneration: gen,
              checkSessionId: sessId,
            }).then(() => {
              if (ended || epoch !== startEpoch || channel !== startDc ||
                  activeTrustedSession !== activeTrusted ||
                  fileStatuses?.activeGeneration() !== gen ||
                  fileStatuses?.currentCheckSessionId() !== sessId) {
                return;
              }
              boundFileStatusSession = { accessGeneration: gen, checkSessionId: sessId };
              if (latestCatalog?.access_generation === gen) transfers?.configure(latestCatalog);
              scheduleOwnedFileVerificationIfNeeded();
            }).catch(() => {});
            return;
          }
          scheduleOwnedFileVerificationIfNeeded();
        },
        onSnapshot: () => {
          if (ended) return;
          scheduleOwnedFileVerificationIfNeeded();
        },
        onDelta: fsEvent => {
          if (ended) return;
          const pendingIds = fsEvent.changed
            .filter(s => s.verificationState === 'pending')
            .map(s => s.itemId);
          if (pendingIds.length > 0) {
            scheduleOwnedFileVerificationIfNeeded(new Set(pendingIds));
          }
        },
      });
      reader = catalogReader(frame => {
        watch();
        dc.send(frame);
      }, catalog => {
        if (ended || channel !== dc) return;
        clearTimeout(timer);
        if (isUint64(catalog.revision)) {
          const rev = BigInt(catalog.revision);
          if (rev > latestRevision) latestRevision = rev;
        }
        const prevGen = fileStatuses?.activeGeneration();
        latestCatalog = catalog;
        cursors?.sync(catalog);
        const wasSubscribed = drags?.subscribed();
        const hadZoneDrag = drags?.zoneDragSubscribed();
        drags?.sync(catalog);
        if (wasSubscribed !== drags?.subscribed() || hadZoneDrag !== drags?.zoneDragSubscribed()) {
          dragSubscriptionEpoch++;
        }
        const fsOk = fileStatuses?.sync(catalog) ?? false;
        const bound = !activeTrustedSession || (boundFileStatusSession &&
          boundFileStatusSession.accessGeneration === catalog.access_generation &&
          boundFileStatusSession.checkSessionId === fileStatuses?.currentCheckSessionId());
        transfers?.configure(fsOk && bound ? catalog : null);
        if (!fsOk) {
          cancelOwnedVerifications(true);
        } else if (prevGen && prevGen !== catalog.access_generation) {
          cancelOwnedVerifications(true);
        } else {
          scheduleOwnedFileVerificationIfNeeded();
        }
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
      if (ended || channel !== dc) return;
      if (fileStatuses?.receiveFrame(data)) return;
      if (data instanceof ArrayBuffer || data instanceof Uint8Array) {
        if (transfers && data.byteLength <= 32768) {
          try {
            if (transfers.receive(JSON.parse(new TextDecoder().decode(data)))) return;
          } catch { return end('INVALID_CATALOG'); }
        }
        if (drags?.receiveEvent(data) || isDragEventFrame(data)) return;
      }
      try {
        if (!reader) invalid();
        reader.read(data);
      } catch { end('INVALID_CATALOG'); }
    };
    dc.onclose = () => { if (channel === dc) end('CHANNEL_CLOSED'); };
    dc.onerror = () => { if (channel === dc) end('CHANNEL_ERROR'); };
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
      if (pc) return;
      watch();
      role = event.role;
      admittedDeviceId = event.deviceId;
      if (event.trustedSession && nativeGuest) {
        activeTrustedSession = event.trustedSession;
        activeOwnerVerifier = nativeGuest.createOwnerVerifier({
          guestSessionId: event.trustedSession.guestSessionId,
          deviceId: event.deviceId,
        });
      } else if (nativeGuest) {
        // Temporary guest route under nativeGuest MUST NOT access local files or bindings.
        activeTrustedSession = undefined;
        activeOwnerVerifier = undefined;
      }
      // joinSpaceGuest validates all ICE servers before emitting admission.
      const peer = createPeer({ iceServers: event.iceServers });
      pc = peer;
      const key = event.signingKey;
      const trusted = event.trustedSession;
      const directNative = trusted && nativeGuest?.signDirect && nativeGuest.redeemDirect &&
        nativeGuest.bindFileStatusSession ? nativeGuest : undefined;
      if ((key && !trusted) || directNative) {
        function directSession(grant: DirectGrant): DirectGrantSession {
          if (ended || !trusted || activeTrustedSession !== trusted || pc !== peer ||
              channel?.readyState !== 'open' || !boundFileStatusSession ||
              boundFileStatusSession.accessGeneration !== grant.access_generation ||
              boundFileStatusSession.checkSessionId !== fileStatuses?.currentCheckSessionId()) {
            throw new Error('Inactive direct transfer session');
          }
          return { spaceId: signal.spaceId, guestSessionId: trusted.guestSessionId, grant };
        }
        transfers = createTransferGuest({
          spaceId: signal.spaceId, selfId: event.deviceId, organizerId: event.organizerId,
          organizerPublicKeyB64: event.organizerPublicKey, iceServers: event.iceServers, createPeer,
          status: id => fileStatuses?.fileStatus(id),
          owner: id => {
            const author = latestCatalog?.items.find(row => row.item_id === id && row.kind === 'file')?.author_device_id;
            return typeof author === 'string' ? author : null;
          },
          async sign(bytes, grant) {
            if (!directNative && key) {
              return base64UrlEncode(new Uint8Array(await crypto.subtle.sign(
                { name: 'ECDSA', hash: 'SHA-256' }, key, new Uint8Array(bytes))));
            }
            // IPC accepts only structured direct-link fields. Rust re-creates the signed bytes.
            const parts = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
            if (!Array.isArray(parts) || parts.length !== 6 || !parts.every(part => typeof part === 'string') ||
                parts[0] !== 'dd-space-direct-v1' || parts[1] !== grant.signature_b64 ||
                parts[2] !== admittedDeviceId || !['offer', 'answer', 'ice', 'proof'].includes(parts[3])) {
              throw new Error('Invalid direct signal');
            }
            return directNative!.signDirect!({
              ...directSession(grant), kind: parts[3], payload: parts[4], mid: parts[5] || null,
            });
          },
          metadata: id => ({ size: Number(latestCatalog?.items.find(row => row.item_id === id)?.file_size_bytes) }),
          onActivity: trackSpaceActivity(),
          onDownload: options?.onDownload,
          readChunk: directNative?.readDirectChunk ? (grant, peerDeviceId, offset) =>
            directNative.readDirectChunk!({ ...directSession(grant), peerDeviceId, offset }) : undefined,
          redeem: directNative ? (grant, peerDeviceId) =>
            directNative.redeemDirect!({ ...directSession(grant), peerDeviceId }) : undefined,
          send(frame) {
            const data = new TextEncoder().encode(JSON.stringify(frame));
            if (ended || pc !== peer || channel?.readyState !== 'open' ||
                data.length > Math.min(peer.sctp?.maxMessageSize || 32768, 32768) ||
                channel.bufferedAmount + data.length > 524288) return false;
            channel.send(data);
            return true;
          },
        });
      }
      cursors = connectCursorGuest({
        pc: peer, selfId: event.deviceId, role, spaceId: signal.spaceId,
        current: () => !ended && pc === peer && channel !== undefined && channel.readyState === 'open',
        onCursor: cursor => notify({ type: 'cursor', cursor }),
        onMessage: data => (ended || pc !== peer || !drags ? false : (drags.receivePreview(data) || isDragPreviewFrame(data))),
        onDetach: () => { if (!ended && pc === peer) drags?.reset(); },
      });
      drags = createDragGuest({
        selfId: event.deviceId,
        role: () => role,
        spaceId: signal.spaceId,
        current: () => !ended && pc === peer && channel !== undefined && channel.readyState === 'open',
        sendControl: frame => {
          if (ended || pc !== peer || !channel || channel.readyState !== 'open') return false;
          channel.send(frame);
          return true;
        },
        sendPreview: bytes => cursors?.sendUnordered(bytes) ?? false,
        isPreviewOpen: () => cursors?.isOpen() ?? false,
        isUnorderedAttached: () => cursors?.isAttached() ?? false,
        onDrag: drag => { notify({ type: 'drag', drag }); },
        zoneDrag: true,
      }, options?.dragClock);
      peer.ondatachannel = e => { if (!ended && pc === peer) accept(e.channel); };
      peer.onconnectionstatechange = () => {
        if (ended || pc !== peer) return;
        if (peer.connectionState === 'failed' || peer.connectionState === 'closed') end('CONNECTION_FAILED');
      };
      peer.onicecandidate = ({ candidate }) => {
        if (ended || pc !== peer || !candidate?.candidate || relay.test(candidate.candidate)) return;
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
  function resolveCurrentLooseCard(item: SpaceCatalog['items'][number]) {
    const catalog = reader?.currentCatalog();
    if (!catalog || !isPlainObject(item) || item.deleted || item.zone_id != null ||
        (item.space_id !== undefined && item.space_id !== signal.spaceId)) return null;
    const cur = catalog.items.find(row => row?.item_id === item.item_id);
    if (!cur || cur.deleted || cur.zone_id != null ||
        cur.item_revision !== item.item_revision ||
        cur.access_generation !== item.access_generation ||
        !canMoveCard(role, cur)) {
      return null;
    }
    return cur;
  }
  function resolveCurrentZone(zone: SpaceCatalogZone) {
    const catalog = reader?.currentCatalog();
    if (!catalog || !isPlainObject(zone) || 'item_id' in zone) return null;
    const input = zone as unknown as Record<string, unknown>;
    if (input.space_id !== undefined && input.space_id !== signal.spaceId) return null;
    if (!isNonBlankIdentifier(zone.zone_id) || !isUint64(zone.revision) || zone.revision === '0') return null;
    let cur: SpaceCatalogZone | undefined;
    for (const entry of catalog.zones) {
      if (entry?.zone_id === zone.zone_id) {
        if (cur) return null;
        cur = entry;
      }
    }
    if (!cur || cur.revision !== zone.revision || !isValidGeometry(cur as unknown as Record<string, unknown>)) {
      return null;
    }
    return { catalog, zone: cur };
  }
  function resolveCurrentNestedCard(
    item: SpaceCatalog['items'][number],
    parentZone?: SpaceCatalogZone | string,
  ) {
    const catalog = reader?.currentCatalog();
    if (!catalog || !isPlainObject(item) || item.deleted || item.zone_id == null) return null;
    if (item.space_id !== undefined && item.space_id !== signal.spaceId) return null;
    if (!isIdentifier(item.item_id) || !isNonBlankIdentifier(item.zone_id)) return null;
    let cur: SpaceCatalog['items'][number] | undefined;
    for (const entry of catalog.items) {
      if (entry?.item_id === item.item_id) {
        if (cur) return null;
        cur = entry;
      }
    }
    if (!cur || cur.deleted || cur.zone_id !== item.zone_id) return null;
    const itemRevision = cur.item_revision;
    if (!isUint64(itemRevision) || itemRevision !== item.item_revision ||
        cur.access_generation !== catalog.access_generation ||
        item.access_generation !== catalog.access_generation ||
        !isValidGeometry(cur)) {
      return null;
    }
    let zone: SpaceCatalogZone | undefined;
    for (const entry of catalog.zones) {
      if (entry?.zone_id === cur.zone_id) {
        if (zone) return null;
        zone = entry;
      }
    }
    if (!zone || !isUint64(zone.revision) || zone.revision === '0' ||
        !isValidGeometry(zone as unknown as Record<string, unknown>)) {
      return null;
    }
    if (parentZone !== undefined) {
      if (typeof parentZone === 'string') {
        if (parentZone !== zone.revision) return null;
      } else {
        if (!isPlainObject(parentZone) || 'item_id' in parentZone) return null;
        const parentInput = parentZone as unknown as Record<string, unknown>;
        if (parentInput.space_id !== undefined && parentInput.space_id !== signal.spaceId) return null;
        if (parentZone.zone_id !== zone.zone_id || parentZone.revision !== zone.revision) return null;
      }
    }
    return { catalog, item: cur, itemRevision, zone };
  }
  async function move(item: SpaceCatalog['items'][number], x: number, y: number) {
    const startDc = channel;
    const startEpoch = epoch;
    if (ended || signing || pendingMove || zoneSigning || pendingZone || !startDc ||
        startDc.readyState !== 'open' || !reader?.currentItem(item)) {
      throw new Error('Card is unavailable or a move is pending');
    }
    signing = true;
    try {
      const { id, frame } = await signal.signMove(item, x, y);
      if (ended || epoch !== startEpoch || role !== 'member' || channel !== startDc ||
          zoneSigning || pendingZone || startDc.readyState !== 'open' || !reader.currentItem(item)) {
        throw new Error('Card changed');
      }
      pendingMove = { id, timer: setTimeout(() => finishMove(id, 'timeout'), moveTimeoutMs) };
      try { startDc.send(frame); } catch (error) {
        clearTimeout(pendingMove.timer);
        pendingMove = undefined;
        throw error;
      }
      return id;
    } finally {
      signing = false;
    }
  }
  function beginDrag(item: SpaceCatalog['items'][number], parentZone?: SpaceCatalogZone) {
    if (ended || role !== 'member' || !channel || channel.readyState !== 'open' || !drags) return false;
    if (isPlainObject(item) && item.zone_id != null) {
      if (!drags.zoneDragSubscribed()) return false;
      const resolved = resolveCurrentNestedCard(item, parentZone);
      if (!resolved) return false;
      return drags.begin(resolved.item);
    }
    const cur = resolveCurrentLooseCard(item);
    if (!cur) return false;
    return drags.begin(cur);
  }
  function beginZoneDrag(zone: SpaceCatalogZone) {
    if (ended || role !== 'member' || !channel || channel.readyState !== 'open' || !drags ||
        !drags.zoneDragSubscribed()) return false;
    const resolved = resolveCurrentZone(zone);
    if (!resolved) return false;
    return drags.beginZone(resolved.zone);
  }
  function previewDrag(token: string, x: number, y: number) {
    if (ended || role !== 'member' || !channel || channel.readyState !== 'open' || !drags) return false;
    return drags.preview(token, x, y);
  }
  function cancelDrag(token: string) {
    if (ended || role !== 'member' || !channel || channel.readyState !== 'open' || !drags) return false;
    return drags.cancel(token);
  }
  async function finishDrag(item: SpaceCatalog['items'][number], x: number, y: number, dragToken: string) {
    if (!isDragToken(dragToken)) {
      throw new Error('Invalid drag token');
    }
    const startDc = channel;
    const startDrags = drags;
    const subscriptionEpoch = dragSubscriptionEpoch;
    const startEpoch = epoch;
    if (ended || role !== 'member' || signing || pendingMove || zoneSigning || pendingZone ||
        !startDc || startDc.readyState !== 'open' || !startDrags || !startDrags.subscribed()) {
      throw new Error('Drag finish is unavailable');
    }
    const cur = resolveCurrentLooseCard(item);
    const startGen = startDrags.generation();
    if (!cur || !startGen || !startDrags.canFinish(cur, x, y, dragToken)) {
      throw new Error('Card cannot finish drag');
    }
    signing = true;
    try {
      const { id, frame } = await signal.signMove(cur, x, y, dragToken);
      const still = resolveCurrentLooseCard(cur);
      if (ended || epoch !== startEpoch || role !== 'member' || channel !== startDc ||
          startDc.readyState !== 'open' || pendingMove || zoneSigning || pendingZone ||
          subscriptionEpoch !== dragSubscriptionEpoch || drags !== startDrags || !startDrags.subscribed() || startDrags.generation() !== startGen ||
          !still || still.item_revision !== cur.item_revision || still.access_generation !== startGen ||
          !startDrags.canFinish(still, x, y, dragToken) ||
          frame.byteLength === 0 || frame.byteLength > zoneFrameLimit()) {
        throw new Error('Session or card changed during drag finish signing');
      }
      pendingMove = { id, timer: setTimeout(() => finishMove(id, 'timeout'), moveTimeoutMs) };
      try { startDc.send(frame); } catch (error) {
        clearTimeout(pendingMove.timer);
        pendingMove = undefined;
        throw error;
      }
      return id;
    } finally {
      signing = false;
    }
  }
  async function finishZoneDrag(
    zone: SpaceCatalogZone,
    x: number,
    y: number,
    dragToken: string,
  ): Promise<SpaceZoneCommandOutcome> {
    if (!isDragToken(dragToken)) {
      throw new Error('Invalid drag token');
    }
    if (typeof x !== 'number' || typeof y !== 'number' ||
        !Number.isFinite(x) || !Number.isFinite(y) || Math.abs(x) > 1e7 || Math.abs(y) > 1e7) {
      throw new Error('Drag coordinates out of range');
    }
    const startDc = channel;
    const startDrags = drags;
    const subscriptionEpoch = dragSubscriptionEpoch;
    const startEpoch = epoch;
    const identity = signal.sessionIdentity();
    const catalog = reader?.currentCatalog();
    if (ended || role !== 'member' || !identity || identity.spaceId !== signal.spaceId ||
        signing || pendingMove || zoneSigning || pendingZone ||
        !startDc || startDc.readyState !== 'open' ||
        reader?.canSendZoneCommands() !== true || !supportsZoneDragCatalog(catalog) ||
        !startDrags || !startDrags.subscribed() || !startDrags.zoneDragSubscribed()) {
      throw new Error('Zone drag finish is unavailable');
    }
    const startGen = startDrags.generation();
    const resolved = resolveCurrentZone(zone);
    if (!resolved || !startGen || catalog.access_generation !== startGen ||
        !startDrags.canFinishZone(resolved.zone, x, y, dragToken)) {
      throw new Error('Zone cannot finish drag');
    }
    zoneSigning = true;
    let built: PreparedSpaceZoneCommand;
    try {
      built = await signal.signZoneCommand(
        catalog,
        { action: 'move_zone', zone_id: resolved.zone.zone_id, world_origin: { x, y } },
        { dragToken, expectedZoneRevision: resolved.zone.revision },
      );
    } finally {
      zoneSigning = false;
    }
    const currentIdentity = signal.sessionIdentity();
    const currentCatalog = reader?.currentCatalog();
    const still = resolveCurrentZone(resolved.zone);
    if (ended || epoch !== startEpoch || role !== 'member' || !currentIdentity ||
        currentIdentity.spaceId !== identity.spaceId ||
        currentIdentity.deviceId !== identity.deviceId ||
        currentIdentity.publicKeyB64 !== identity.publicKeyB64 ||
        channel !== startDc || startDc.readyState !== 'open' ||
        signing || pendingMove || pendingZone ||
        reader?.canSendZoneCommands() !== true || !supportsZoneDragCatalog(currentCatalog) ||
        subscriptionEpoch !== dragSubscriptionEpoch || drags !== startDrags || !startDrags.subscribed() || !startDrags.zoneDragSubscribed() ||
        startDrags.generation() !== startGen || currentCatalog.access_generation !== startGen ||
        !still || still.catalog !== currentCatalog ||
        still.zone.zone_id !== resolved.zone.zone_id ||
        still.zone.revision !== resolved.zone.revision ||
        !startDrags.canFinishZone(still.zone, x, y, dragToken)) {
      throw new Error('Session or zone changed during drag finish signing');
    }
    const prepared: PreparedSpaceZoneCommand = {
      ...built,
      frame: new Uint8Array(built.frame) as Uint8Array<ArrayBuffer>,
    };
    return dispatchPreparedZone(prepared, startDc, startEpoch);
  }
  async function finishItemDrag(
    item: SpaceCatalog['items'][number],
    x: number,
    y: number,
    dragToken: string,
    parentZone?: SpaceCatalogZone | string,
  ): Promise<SpaceZoneCommandOutcome> {
    if (!isDragToken(dragToken)) {
      throw new Error('Invalid drag token');
    }
    if (typeof x !== 'number' || typeof y !== 'number' ||
        !Number.isFinite(x) || !Number.isFinite(y) || Math.abs(x) > 1e7 || Math.abs(y) > 1e7) {
      throw new Error('Drag coordinates out of range');
    }
    const startDc = channel;
    const startDrags = drags;
    const subscriptionEpoch = dragSubscriptionEpoch;
    const startEpoch = epoch;
    const identity = signal.sessionIdentity();
    const catalog = reader?.currentCatalog();
    if (ended || role !== 'member' || !identity || identity.spaceId !== signal.spaceId ||
        signing || pendingMove || zoneSigning || pendingZone ||
        !startDc || startDc.readyState !== 'open' ||
        reader?.canSendZoneCommands() !== true || !supportsZoneDragCatalog(catalog) ||
        !startDrags || !startDrags.subscribed() || !startDrags.zoneDragSubscribed()) {
      throw new Error('Item drag finish is unavailable');
    }
    const startGen = startDrags.generation();
    const resolved = resolveCurrentNestedCard(item, parentZone);
    if (!resolved || !startGen || catalog.access_generation !== startGen ||
        !startDrags.canFinish(resolved.item, x, y, dragToken)) {
      throw new Error('Item cannot finish drag');
    }
    zoneSigning = true;
    let built: PreparedSpaceZoneCommand;
    try {
      built = await signal.signZoneCommand(
        catalog,
        { action: 'move_canvas_item', item_id: resolved.item.item_id, target_world_origin: { x, y } },
        {
          dragToken,
          expectedItemRevision: resolved.itemRevision,
          expectedZoneId: resolved.zone.zone_id,
          expectedZoneRevision: resolved.zone.revision,
        },
      );
    } finally {
      zoneSigning = false;
    }
    const currentIdentity = signal.sessionIdentity();
    const currentCatalog = reader?.currentCatalog();
    const still = resolveCurrentNestedCard(resolved.item, resolved.zone);
    if (ended || epoch !== startEpoch || role !== 'member' || !currentIdentity ||
        currentIdentity.spaceId !== identity.spaceId ||
        currentIdentity.deviceId !== identity.deviceId ||
        currentIdentity.publicKeyB64 !== identity.publicKeyB64 ||
        channel !== startDc || startDc.readyState !== 'open' ||
        signing || pendingMove || pendingZone ||
        reader?.canSendZoneCommands() !== true || !supportsZoneDragCatalog(currentCatalog) ||
        subscriptionEpoch !== dragSubscriptionEpoch || drags !== startDrags || !startDrags.subscribed() || !startDrags.zoneDragSubscribed() ||
        startDrags.generation() !== startGen || currentCatalog.access_generation !== startGen ||
        !still || still.catalog !== currentCatalog ||
        !startDrags.canFinish(still.item, x, y, dragToken)) {
      throw new Error('Session or item changed during drag finish signing');
    }
    const prepared: PreparedSpaceZoneCommand = {
      ...built,
      frame: new Uint8Array(built.frame) as Uint8Array<ArrayBuffer>,
    };
    return dispatchPreparedZone(prepared, startDc, startEpoch);
  }
  function activeDrags(): DragActiveSnapshot[] {
    return ended || !drags ? [] : drags.activeDrags();
  }
  function dragPosition(itemOrId: string | SpaceCatalog['items'][number]): DragDisplayPosition | null {
    if (ended) return null;
    // A retained row may no longer exist in the current room or snapshot.
    if (typeof itemOrId !== 'string') {
      if (!isPlainObject(itemOrId)) return null;
      if (itemOrId.space_id !== undefined && itemOrId.space_id !== signal.spaceId) return null;
    }
    const itemId = typeof itemOrId === 'string' ? itemOrId : itemOrId.item_id;
    if (!isIdentifier(itemId)) return null;
    const item = latestCatalog?.items.find(row => row?.item_id === itemId && !row.deleted);
    if (!item) return null;
    const pos = drags?.displayPosition(item);
    if (pos) return pos;
    if (typeof item.board_x === 'number' && Number.isFinite(item.board_x) &&
        typeof item.board_y === 'number' && Number.isFinite(item.board_y)) {
      return { x: item.board_x, y: item.board_y, dragging: false, token: null, peer_id: null };
    }
    return null;
  }
  function zoneDragPosition(zoneOrId: string | SpaceCatalogZone): DragDisplayPosition | null {
    if (ended) return null;
    if (typeof zoneOrId === 'string') {
      if (!isNonBlankIdentifier(zoneOrId)) return null;
    } else {
      if (!isPlainObject(zoneOrId) || 'item_id' in zoneOrId) return null;
      const input = zoneOrId as unknown as Record<string, unknown>;
      if (input.space_id !== undefined && input.space_id !== signal.spaceId) return null;
      if (!isNonBlankIdentifier(zoneOrId.zone_id)) return null;
    }
    const zoneId = typeof zoneOrId === 'string' ? zoneOrId : zoneOrId.zone_id;
    const zone = latestCatalog?.zones.find(row => row?.zone_id === zoneId);
    if (!zone) return null;
    const pos = drags?.displayZonePosition(zone);
    if (pos) return pos;
    if (typeof zone.board_x === 'number' && Number.isFinite(zone.board_x) &&
        typeof zone.board_y === 'number' && Number.isFinite(zone.board_y)) {
      return { x: zone.board_x, y: zone.board_y, dragging: false, token: null, peer_id: null };
    }
    return null;
  }
  function dragSubscribed() {
    return !ended && (drags?.subscribed() ?? false);
  }
  function zoneDragSubscribed() {
    return !ended && (drags?.zoneDragSubscribed() ?? false);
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
  function canFinishZoneDrag() {
    return canSendZoneCommands() && zoneDragSubscribed() && supportsZoneDragCatalog(reader?.currentCatalog());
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
    close: () => end('CANCELLED'), refresh, move, canSendZoneCommands, canFinishZoneDrag, sendZoneCommand, retryZoneCommand,
    beginDrag, beginZoneDrag, previewDrag, cancelDrag, finishDrag, finishZoneDrag, finishItemDrag,
    activeDrags, dragPosition, zoneDragPosition, dragSubscribed, zoneDragSubscribed,
    fileStatus: (itemId: string, expectedContentVersion?: string): SpaceLiveFileStatus | null =>
      ended ? null : (fileStatuses?.fileStatus(itemId, expectedContentVersion) ?? null),
    allFileStatuses: (): Record<string, SpaceLiveFileStatus> =>
      ended ? Object.create(null) : (fileStatuses?.allFileStatuses() ?? Object.create(null)),
    downloadFile: (...args: Parameters<DownloadAPI['downloadFile']>) => transfers?.downloadFile(...args) ?? Promise.resolve(null),
    fileDownloads: () => transfers?.fileDownloads() ?? [],
    downloadResult: (id: string) => transfers?.downloadResult(id),
    forgetDownload: (id: string) => transfers?.forgetDownload(id) ?? false,
    pauseDownload: (id: string) => transfers?.pauseDownload(id) ?? false,
    resumeDownload: (id: string) => transfers?.resumeDownload(id) ?? Promise.resolve(false),
    cancelDownload: (id: string) => transfers?.cancelDownload(id) ?? false,
    requestTransfer: (itemId: string) => transfers?.requestTransfer(itemId) ?? null,
    cancelTransfer: (id: string) => transfers?.cancelTransfer(id) ?? false,
    activeTransferGrants: () => transfers?.activeTransferGrants() ?? [],
    readyTransferIds: () => transfers?.readyTransferIds() ?? [],
    fileStatusSubscribed: (): boolean => !ended && (fileStatuses?.subscribed() ?? false),
    currentCheckSessionId: (): string | null => ended ? null : (fileStatuses?.currentCheckSessionId() ?? null),
    reverifyOwnedFiles,
    relinkOrUpdateLocalBinding,
    publishCursor: (x: number, y: number) => cursors?.publish(x, y) ?? false,
    hideCursor: () => cursors?.hide() ?? false,
  };
}
